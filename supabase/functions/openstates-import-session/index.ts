// supabase/functions/openstates-import-session/index.ts
// Imports Missouri legislative session bills (2027+ default) via OpenStates v3 API
// (chamber-split with full includes) or OpenStates daily bulk CSV zip (zero 1,000-bill cap).

import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { unzipSync } from "npm:fflate@0.8.2";

const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
const supabaseServiceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const supabase = createClient(supabaseUrl, supabaseServiceRoleKey);

const OPEN_STATES_BASE_URL = "https://v3.openstates.org";
const MO_JURISDICTION_ID = "ocd-jurisdiction/country:us/state:mo/government";
// With 10 independent API keys rotating round-robin, 1.2s between calls is ~12s per key.
const RATE_LIMIT_DELAY_MS = 1200;
const BILL_UPSERT_CHUNK_SIZE = 50;
const CHILD_UPSERT_CHUNK_SIZE = 200;

const MO_CHAMBER_DEFAULTS: Record<string, { id: string; name: string }> = {
  lower: {
    id: "ocd-organization/b028938f-599d-4b3a-8d53-fdb9de12e759",
    name: "House",
  },
  upper: {
    id: "ocd-organization/8ff25b39-cd33-4cee-a2a9-d88b80b2c6fe",
    name: "Senate",
  },
};

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-cron-secret",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

// ============================================================
// API KEY ROTATION
// ============================================================

interface ApiKeyInfo {
  api_key: string;
  key_id: number;
  key_name: string;
  calls_remaining: number;
}

interface FetchResult<T> {
  success: boolean;
  data?: T;
  error?: string;
  keyId?: number;
  rateLimited?: boolean;
}

async function getApiKey(): Promise<ApiKeyInfo | null> {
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

  return null;
}

async function logApiCall(keyId: number, success: boolean, wasRateLimited = false): Promise<void> {
  try {
    await supabase.rpc("log_api_key_call", {
      p_key_id: keyId,
      p_success: success,
      p_was_rate_limited: wasRateLimited,
    });
  } catch (err) {
    console.warn("log_api_key_call error:", err);
  }
}

async function fetchOpenStates<T = any>(endpoint: string, params?: URLSearchParams): Promise<FetchResult<T>> {
  const maxRateLimitAttempts = 10;
  const maxTransientAttempts = 3;
  let rateLimitAttempts = 0;
  let transientAttempts = 0;

  while (rateLimitAttempts < maxRateLimitAttempts) {
    const keyInfo = await getApiKey();

    if (!keyInfo) {
      return { success: false, error: "All API keys exhausted", rateLimited: true };
    }

    const queryString = params ? `?${params.toString()}` : "";
    const url = `${OPEN_STATES_BASE_URL}${endpoint}${queryString}`;

    console.log(`[Key ${keyInfo.key_id}/${keyInfo.key_name}] Fetching: ${endpoint}`);

    try {
      const response = await fetch(url, {
        headers: {
          "X-API-KEY": keyInfo.api_key,
          "Accept": "application/json",
        },
        signal: AbortSignal.timeout(25000),
      });

      if (response.status === 429) {
        console.log(`[Key ${keyInfo.key_id}] Rate limited (429), switching...`);
        await response.text().catch(() => "");
        await logApiCall(keyInfo.key_id, false, true);
        rateLimitAttempts++;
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
          error: `API error ${response.status} after ${transientAttempts} attempts: ${errorText.substring(0, 200)}`,
        };
      }

      if (!response.ok) {
        const errorText = await response.text().catch(() => "Unknown error");
        await logApiCall(keyInfo.key_id, false);
        return { success: false, error: `API error ${response.status}: ${errorText.substring(0, 200)}` };
      }

      await logApiCall(keyInfo.key_id, true);
      const data = await response.json();
      return { success: true, data: data as T, keyId: keyInfo.key_id };
    } catch (err: any) {
      if (err?.message?.includes("429")) {
        await logApiCall(keyInfo.key_id, false, true);
        rateLimitAttempts++;
        continue;
      }
      transientAttempts++;
      if (transientAttempts <= maxTransientAttempts) {
        const delayMs = 1500 * transientAttempts;
        console.warn(
          `[Key ${keyInfo.key_id}] Transient fetch error on ${endpoint} (attempt ${transientAttempts}/${maxTransientAttempts}): ${err?.message}, retrying in ${delayMs}ms...`
        );
        await new Promise((r) => setTimeout(r, delayMs));
        continue;
      }
      await logApiCall(keyInfo.key_id, false);
      return { success: false, error: err?.message || String(err) };
    }
  }

  return { success: false, error: "Exhausted all API key attempts", rateLimited: true };
}

// ============================================================
// NORMALIZATION & PARSING HELPERS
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
  if (/^\d+$/.test(s)) {
    return String(parseInt(s, 10));
  }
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

function isPdfLink(link: { url?: string | null; media_type?: string | null }): boolean {
  const media = (link.media_type || "").toLowerCase();
  const url = (link.url || "").toLowerCase();
  return media.includes("pdf") || url.endsWith(".pdf") || url.includes(".pdf?");
}

function findOfficialSourceUrl(sources: Array<{ url?: string; note?: string }> | undefined): string | null {
  if (!sources || sources.length === 0) return null;
  const official = sources.find((s) =>
    typeof s.url === "string" &&
    (s.url.includes("senate.mo.gov") || s.url.includes("house.mo.gov"))
  );
  return official?.url || sources[0]?.url || null;
}

function isSummaryDocument(doc: { note?: string | null; classification?: string | null; primary_link?: string | null }): boolean {
  const cls = (doc.classification || "").toLowerCase();
  const note = (doc.note || "").toLowerCase();
  const url = (doc.primary_link || "").toLowerCase();
  return cls === "summary" || note.includes("summary") || url.includes("sumpdf");
}

// RFC-4180 CSV parser supporting multi-line quoted values and "" escaping.
function parseCsv(text: string): Array<Record<string, string>> {
  const clean = text.charCodeAt(0) === 0xfeff ? text.slice(1) : text;
  const rows: string[][] = [];
  let row: string[] = [];
  let field = "";
  let inQuotes = false;

  for (let i = 0; i < clean.length; i++) {
    const ch = clean[i];
    if (inQuotes) {
      if (ch === '"') {
        if (clean[i + 1] === '"') {
          field += '"';
          i++;
        } else {
          inQuotes = false;
        }
      } else {
        field += ch;
      }
    } else if (ch === '"') {
      inQuotes = true;
    } else if (ch === ",") {
      row.push(field);
      field = "";
    } else if (ch === "\r") {
      if (clean[i + 1] === "\n") i++;
      row.push(field);
      rows.push(row);
      row = [];
      field = "";
    } else if (ch === "\n") {
      row.push(field);
      rows.push(row);
      row = [];
      field = "";
    } else {
      field += ch;
    }
  }

  if (field.length > 0 || row.length > 0) {
    row.push(field);
    rows.push(row);
  }

  if (rows.length < 2) return [];
  const headers = rows[0].map((h) => h.trim());
  const out: Array<Record<string, string>> = [];

  for (let r = 1; r < rows.length; r++) {
    const cols = rows[r];
    if (cols.length === 1 && cols[0] === "") continue;
    const obj: Record<string, string> = {};
    for (let c = 0; c < headers.length; c++) {
      obj[headers[c]] = cols[c] ?? "";
    }
    out.push(obj);
  }

  return out;
}

// Parse Python list literals such as "['bill']" or "['Attorney General', \"Women's Health\"]".
function parsePythonList(raw: string | undefined | null): string[] {
  if (!raw) return [];
  const s = raw.trim();
  if (!s || s === "[]" || s === "null" || s === "None") return [];

  if (s.startsWith("[") && s.endsWith("]")) {
    const inner = s.slice(1, -1).trim();
    if (!inner) return [];
    const items: string[] = [];
    let i = 0;
    while (i < inner.length) {
      while (i < inner.length && (inner[i] === " " || inner[i] === ",")) i++;
      if (i >= inner.length) break;
      const quote = inner[i];
      if (quote === "'" || quote === '"') {
        i++;
        let val = "";
        while (i < inner.length && inner[i] !== quote) {
          if (inner[i] === "\\" && i + 1 < inner.length) {
            val += inner[i + 1];
            i += 2;
          } else {
            val += inner[i];
            i++;
          }
        }
        i++; // closing quote
        items.push(val);
      } else {
        let val = "";
        while (i < inner.length && inner[i] !== ",") {
          val += inner[i];
          i++;
        }
        const trimmed = val.trim();
        if (trimmed) items.push(trimmed);
      }
    }
    return items;
  }

  return [s];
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

// ============================================================
// UNIFIED BILL NORMALIZATION (API & CSV)
// ============================================================

interface NormalizedDoc {
  openstates_document_id: string | null;
  document_type: "version" | "document";
  note: string;
  document_date: string | null;
  classification: string | null;
  links: Array<{ url: string; media_type: string | null }>;
  primary_link: string | null;
  primary_media_type: string | null;
}

interface NormalizedAction {
  openstates_action_id: string | null;
  action_date: string;
  action_description: string;
  action_classification: string[];
  action_order: number | null;
  organization_id: string | null;
  organization_name: string | null;
  organization_classification: string | null;
  chamber: string | null;
  related_entities: any[];
}

interface NormalizedSponsor {
  openstates_sponsorship_id: string | null;
  name: string;
  entity_type: string;
  is_primary: boolean;
  sponsorship_classification: string;
  openstates_person_id: string | null;
  party: string | null;
  role_title: string | null;
  role_org_classification: string | null;
  district: string | null;
  division_id: string | null;
  chamber: string | null;
  organization_id: string | null;
  organization_name: string | null;
  organization_classification: string | null;
}

interface NormalizedBill {
  openstates_bill_id: string;
  bill_identifier: string;
  billData: Record<string, any>;
  actions: NormalizedAction[];
  sponsors: NormalizedSponsor[];
  documents: NormalizedDoc[];
  hasPdfVersion: boolean;
  versionCount: number;
  actionCount: number;
}

function normalizeFromApiBill(bill: any, fallbackSession: string): NormalizedBill {
  const sponsorships = Array.isArray(bill.sponsorships) ? bill.sponsorships : [];
  const actionsRaw = Array.isArray(bill.actions) ? bill.actions : [];
  const versionsRaw = Array.isArray(bill.versions) ? bill.versions : [];
  const documentsRaw = Array.isArray(bill.documents) ? bill.documents : [];
  const abstractsRaw = Array.isArray(bill.abstracts) ? bill.abstracts : [];
  const sourcesRaw = Array.isArray(bill.sources) ? bill.sources : [];

  const primarySponsor = sponsorships.find((s: any) => s.primary) || sponsorships[0] || null;

  const passedLower = actionsRaw.some(
    (a: any) => a.classification?.includes("passage") && a.organization?.classification === "lower"
  );
  const passedUpper = actionsRaw.some(
    (a: any) => a.classification?.includes("passage") && a.organization?.classification === "upper"
  );
  const signedByGovernor = actionsRaw.some((a: any) => a.classification?.includes("executive-signature"));
  const vetoed = actionsRaw.some((a: any) => a.classification?.includes("executive-veto"));

  const actions: NormalizedAction[] = [];
  for (let idx = 0; idx < actionsRaw.length; idx++) {
    const a = actionsRaw[idx];
    const actionDate = toDate(a.date);
    const description = (a.description || "").trim();
    if (!actionDate || !description) continue;
    actions.push({
      openstates_action_id: a.id || null,
      action_date: actionDate,
      action_description: description,
      action_classification: Array.isArray(a.classification) ? a.classification : [],
      action_order: typeof a.order === "number" ? a.order : idx + 1,
      organization_id: a.organization?.id || null,
      organization_name: a.organization?.name || null,
      organization_classification: a.organization?.classification || null,
      chamber: a.organization?.classification || null,
      related_entities: Array.isArray(a.related_entities)
        ? a.related_entities.map((re: any) => ({
            name: re.name,
            entity_type: re.entity_type,
            organization: re.organization || null,
            person: re.person || null,
          }))
        : [],
    });
  }

  const sponsors: NormalizedSponsor[] = sponsorships
    .filter((s: any) => s && s.name)
    .map((s: any) => ({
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

  const documents: NormalizedDoc[] = [];
  let hasPdfVersion = false;

  for (const v of versionsRaw) {
    const links = Array.isArray(v.links)
      ? v.links.filter((l: any) => l?.url).map((l: any) => ({ url: l.url, media_type: l.media_type || null }))
      : [];
    const primary = links.find(isPdfLink) || links[0] || null;
    if (links.some(isPdfLink)) hasPdfVersion = true;
    documents.push({
      openstates_document_id: v.id || null,
      document_type: "version",
      note: (v.note || "Introduced").trim(),
      document_date: toDate(v.date),
      classification: v.classification || null,
      links,
      primary_link: primary?.url || null,
      primary_media_type: primary?.media_type || null,
    });
  }

  for (const d of documentsRaw) {
    const links = Array.isArray(d.links)
      ? d.links.filter((l: any) => l?.url).map((l: any) => ({ url: l.url, media_type: l.media_type || null }))
      : [];
    const primary = links.find(isPdfLink) || links[0] || null;
    if (links.some(isPdfLink)) hasPdfVersion = true;
    documents.push({
      openstates_document_id: d.id || null,
      document_type: "document",
      note: (d.note || "Document").trim(),
      document_date: toDate(d.date),
      classification: d.classification || null,
      links,
      primary_link: primary?.url || null,
      primary_media_type: primary?.media_type || null,
    });
  }

  // Official summary link safeguard (factual text/html reference when abstracts + official source URL exist)
  const officialSourceUrl = findOfficialSourceUrl(sourcesRaw);
  if (abstractsRaw.length > 0 && officialSourceUrl && !documents.some(isSummaryDocument)) {
    documents.push({
      openstates_document_id: null,
      document_type: "document",
      note: "Bill Summary (Introduced)",
      document_date: toDate(bill.latest_action_date) || toDate(bill.first_action_date),
      classification: "summary",
      links: [{ url: officialSourceUrl, media_type: "text/html" }],
      primary_link: officialSourceUrl,
      primary_media_type: "text/html",
    });
  }

  const nowIso = new Date().toISOString();
  const billData: Record<string, any> = {
    openstates_bill_id: bill.id,
    jurisdiction: "mo",
    session: bill.session || fallbackSession,
    bill_identifier: bill.identifier,
    title: bill.title,
    classification: bill.classification || [],
    subjects: bill.subject || [],
    from_organization_id: bill.from_organization?.id || null,
    from_organization_name: bill.from_organization?.name || null,
    from_organization_classification: bill.from_organization?.classification || null,
    abstracts: abstractsRaw,
    primary_abstract: abstractsRaw[0]?.abstract || null,
    other_titles: bill.other_titles || [],
    other_identifiers: bill.other_identifiers || [],
    related_bills: Array.isArray(bill.related_bills)
      ? bill.related_bills.map((rb: any) => ({
          identifier: rb.identifier,
          legislative_session: rb.legislative_session,
          relation_type: rb.relation_type,
        }))
      : [],
    first_action_date: toDate(bill.first_action_date) || actions[0]?.action_date || null,
    latest_action_date: toDate(bill.latest_action_date) || actions[actions.length - 1]?.action_date || null,
    latest_action_description: bill.latest_action_description || actions[actions.length - 1]?.action_description || null,
    latest_passage_date: toDate(bill.latest_passage_date),
    openstates_created_at: toTimestamp(bill.created_at),
    openstates_updated_at: toTimestamp(bill.updated_at),
    openstates_url:
      bill.openstates_url ||
      `https://openstates.org/mo/bills/${bill.session || fallbackSession}/${String(bill.identifier || "").replace(/\s+/g, "")}/`,
    sources: sourcesRaw,
    extras: bill.extras || {},
    passed_lower: passedLower,
    passed_upper: passedUpper,
    signed_by_governor: signedByGovernor,
    vetoed,
    sponsor_count: sponsors.length,
    action_count: actions.length,
    version_count: versionsRaw.length,
    document_count: documents.filter((d) => d.document_type === "document").length,
    primary_sponsor_name: primarySponsor?.name || null,
    primary_sponsor_party: normalizeParty(primarySponsor?.person?.party),
    primary_sponsor_district: normalizeDistrict(primarySponsor?.person?.current_role?.district),
    openstates_data: bill,
    last_synced_at: nowIso,
    sync_error: null,
  };

  if (passedLower) {
    const a = actionsRaw.find((x: any) => x.classification?.includes("passage") && x.organization?.classification === "lower");
    if (a) billData.passed_lower_date = toDate(a.date);
  }
  if (passedUpper) {
    const a = actionsRaw.find((x: any) => x.classification?.includes("passage") && x.organization?.classification === "upper");
    if (a) billData.passed_upper_date = toDate(a.date);
  }
  if (signedByGovernor) {
    const a = actionsRaw.find((x: any) => x.classification?.includes("executive-signature"));
    if (a) billData.signed_date = toDate(a.date);
  }
  if (vetoed) {
    const a = actionsRaw.find((x: any) => x.classification?.includes("executive-veto"));
    if (a) billData.veto_date = toDate(a.date);
  }

  return {
    openstates_bill_id: bill.id,
    bill_identifier: bill.identifier,
    billData,
    actions,
    sponsors,
    documents,
    hasPdfVersion,
    versionCount: versionsRaw.length,
    actionCount: actions.length,
  };
}

// ============================================================
// SHARED BATCH PERSISTENCE
// ============================================================

interface PersistStats {
  imported: number;
  updated: number;
  skipped: number;
  actionsWritten: number;
  sponsorsWritten: number;
  documentsWritten: number;
  errors: Array<{ bill_id: string; error: string }>;
}

async function persistBillBatch(
  items: NormalizedBill[],
  options: {
    updateExisting: boolean;
    defaultPosition: string | null;
    defaultPriority: string | null;
  }
): Promise<PersistStats> {
  const stats: PersistStats = {
    imported: 0,
    updated: 0,
    skipped: 0,
    actionsWritten: 0,
    sponsorsWritten: 0,
    documentsWritten: 0,
    errors: [],
  };

  for (let start = 0; start < items.length; start += BILL_UPSERT_CHUNK_SIZE) {
    const chunk = items.slice(start, start + BILL_UPSERT_CHUNK_SIZE);
    const osIds = chunk.map((c) => c.openstates_bill_id);

    const { data: existingRows, error: lookupError } = await supabase
      .from("legislation_tracked_bills")
      .select("id, openstates_bill_id, current_bill_text, text_extraction_deferred")
      .in("openstates_bill_id", osIds);

    if (lookupError) {
      stats.errors.push({ bill_id: `chunk:${start}`, error: lookupError.message });
      continue;
    }

    const existingMap = new Map<string, { id: string; hasText: boolean }>();
    for (const row of existingRows || []) {
      existingMap.set(row.openstates_bill_id, {
        id: row.id,
        hasText: Boolean(row.current_bill_text) || Boolean(row.text_extraction_deferred),
      });
    }

    const newItems: NormalizedBill[] = [];
    const updateItems: NormalizedBill[] = [];

    for (const item of chunk) {
      if (existingMap.has(item.openstates_bill_id)) {
        if (options.updateExisting) {
          updateItems.push(item);
        } else {
          stats.skipped++;
        }
      } else {
        newItems.push(item);
      }
    }

    const persistedItems: Array<{ item: NormalizedBill; billId: string; hasText: boolean }> = [];

    if (newItems.length > 0) {
      const insertPayloads = newItems.map((it) => ({
        ...it.billData,
        position: options.defaultPosition,
        priority: options.defaultPriority,
      }));
      const { data: inserted, error: insErr } = await supabase
        .from("legislation_tracked_bills")
        .upsert(insertPayloads, { onConflict: "openstates_bill_id" })
        .select("id, openstates_bill_id, current_bill_text, text_extraction_deferred");

      if (insErr) {
        stats.errors.push({ bill_id: `insert:${start}`, error: insErr.message });
      } else {
        const byOsId = new Map<string, NormalizedBill>(newItems.map((it) => [it.openstates_bill_id, it]));
        for (const row of inserted || []) {
          const matched = byOsId.get(row.openstates_bill_id);
          if (matched) {
            stats.imported++;
            persistedItems.push({
              item: matched,
              billId: row.id,
              hasText: Boolean(row.current_bill_text) || Boolean(row.text_extraction_deferred),
            });
          }
        }
      }
    }

    if (updateItems.length > 0) {
      // Omit position/priority so updates never clobber user-curated committee positions.
      const updatePayloads = updateItems.map((it) => ({ ...it.billData }));
      const { data: updated, error: updErr } = await supabase
        .from("legislation_tracked_bills")
        .upsert(updatePayloads, { onConflict: "openstates_bill_id" })
        .select("id, openstates_bill_id, current_bill_text, text_extraction_deferred");

      if (updErr) {
        stats.errors.push({ bill_id: `update:${start}`, error: updErr.message });
      } else {
        const byOsId = new Map<string, NormalizedBill>(updateItems.map((it) => [it.openstates_bill_id, it]));
        for (const row of updated || []) {
          const matched = byOsId.get(row.openstates_bill_id);
          if (matched) {
            stats.updated++;
            persistedItems.push({
              item: matched,
              billId: row.id,
              hasText: Boolean(row.current_bill_text) || Boolean(row.text_extraction_deferred),
            });
          }
        }
      }
    }

    if (persistedItems.length === 0) continue;

    // 1. Actions (bulk upsert with ON CONFLICT DO NOTHING)
    const allActions: any[] = [];
    for (const { item, billId } of persistedItems) {
      for (const a of item.actions) {
        allActions.push({ bill_id: billId, ...a, is_new: true });
      }
    }
    const dedupedActions = dedupeActionRecords(allActions);
    for (let i = 0; i < dedupedActions.length; i += CHILD_UPSERT_CHUNK_SIZE) {
      const batch = dedupedActions.slice(i, i + CHILD_UPSERT_CHUNK_SIZE);
      const { data: actRows, error: actErr } = await supabase
        .from("legislation_bill_actions")
        .upsert(batch, { onConflict: "bill_id,action_date,action_description", ignoreDuplicates: true })
        .select("id");
      if (actErr) {
        stats.errors.push({ bill_id: `actions:${start}`, error: actErr.message });
      } else {
        stats.actionsWritten += actRows?.length ?? 0;
      }
    }

    // 2. Sponsors (bulk upsert with ON CONFLICT DO NOTHING)
    const allSponsors: any[] = [];
    for (const { item, billId } of persistedItems) {
      for (const s of item.sponsors) {
        allSponsors.push({ bill_id: billId, ...s });
      }
    }
    const dedupedSponsors = dedupeSponsorRecords(allSponsors);
    for (let i = 0; i < dedupedSponsors.length; i += CHILD_UPSERT_CHUNK_SIZE) {
      const batch = dedupedSponsors.slice(i, i + CHILD_UPSERT_CHUNK_SIZE);
      const { data: spRows, error: spErr } = await supabase
        .from("legislation_bill_sponsors")
        .upsert(batch, { onConflict: "bill_id,name,sponsorship_classification", ignoreDuplicates: true })
        .select("id");
      if (spErr) {
        stats.errors.push({ bill_id: `sponsors:${start}`, error: spErr.message });
      } else {
        stats.sponsorsWritten += spRows?.length ?? 0;
      }
    }

    // 3. Documents (table has no unique constraint other than id -> query existing once per chunk)
    const chunkBillIds = persistedItems.map((p) => p.billId);
    const { data: existingDocs, error: docLookupErr } = await supabase
      .from("legislation_bill_documents")
      .select("bill_id, document_type, note, classification, primary_link")
      .in("bill_id", chunkBillIds);

    if (docLookupErr) {
      stats.errors.push({ bill_id: `docs_lookup:${start}`, error: docLookupErr.message });
    } else {
      const existingDocKeys = new Set<string>();
      const billsWithSummary = new Set<string>();
      for (const ed of existingDocs || []) {
        existingDocKeys.add(`${ed.bill_id}|${ed.document_type}|${ed.note}`);
        if (isSummaryDocument(ed)) {
          billsWithSummary.add(ed.bill_id);
        }
      }

      const docsToInsert: any[] = [];
      for (const { item, billId } of persistedItems) {
        for (const d of item.documents) {
          const key = `${billId}|${d.document_type}|${d.note}`;
          if (existingDocKeys.has(key)) continue;
          if (d.classification === "summary" && d.primary_media_type === "text/html" && billsWithSummary.has(billId)) {
            continue;
          }
          existingDocKeys.add(key);
          if (isSummaryDocument(d)) billsWithSummary.add(billId);
          docsToInsert.push({
            bill_id: billId,
            openstates_document_id: d.openstates_document_id,
            document_type: d.document_type,
            note: d.note,
            document_date: d.document_date,
            classification: d.classification,
            links: d.links,
            primary_link: d.primary_link,
            primary_media_type: d.primary_media_type,
            is_new: true,
          });
        }
      }

      for (let i = 0; i < docsToInsert.length; i += CHILD_UPSERT_CHUNK_SIZE) {
        const batch = docsToInsert.slice(i, i + CHILD_UPSERT_CHUNK_SIZE);
        const { data: docRows, error: docErr } = await supabase
          .from("legislation_bill_documents")
          .insert(batch)
          .select("id");
        if (docErr) {
          stats.errors.push({ bill_id: `docs_insert:${start}`, error: docErr.message });
        } else {
          stats.documentsWritten += docRows?.length ?? 0;
        }
      }
    }

    // 4. Update legislation_bill_sync_status
    const nowIso = new Date().toISOString();
    const syncStatusRows = persistedItems.map(({ item, billId, hasText }) => ({
      bill_id: billId,
      last_import_at: nowIso,
      last_detail_sync_at: nowIso,
      needs_detail_sync: false,
      needs_text_extract: item.hasPdfVersion && !hasText,
      version_count_at_sync: item.versionCount,
      action_count_at_sync: item.actionCount,
      updated_at: nowIso,
    }));

    const { error: statusErr } = await supabase
      .from("legislation_bill_sync_status")
      .upsert(syncStatusRows, { onConflict: "bill_id" });
    if (statusErr) {
      stats.errors.push({ bill_id: `sync_status:${start}`, error: statusErr.message });
    }
  }

  return stats;
}

// ============================================================
// CSV MODE LOADER
// ============================================================

async function resolveLatestCsvUrl(session: string): Promise<{ url: string; apiCalls: number }> {
  const params = new URLSearchParams();
  params.append("include", "legislative_sessions");
  const res = await fetchOpenStates<any>(`/jurisdictions/${MO_JURISDICTION_ID}`, params);
  if (!res.success || !res.data) {
    throw new Error(res.error || "Failed to query OpenStates jurisdiction sessions");
  }
  const sessions = Array.isArray(res.data.legislative_sessions) ? res.data.legislative_sessions : [];
  const match = sessions.find((s: any) => String(s.identifier) === String(session));
  if (!match) {
    throw new Error(`Session '${session}' not found in OpenStates MO legislative_sessions`);
  }
  const downloads = Array.isArray(match.downloads) ? match.downloads : [];
  const csvDownload = downloads.find(
    (d: any) => d.data_type === "csv" || String(d.url || "").toLowerCase().endsWith(".zip")
  );
  if (!csvDownload?.url) {
    throw new Error(`No CSV bulk download URL published for MO session '${session}'`);
  }
  return { url: csvDownload.url, apiCalls: 1 };
}

function findZipEntry(files: Record<string, Uint8Array>, suffix: string): string | null {
  const decoder = new TextDecoder("utf-8");
  for (const [name, bytes] of Object.entries(files)) {
    if (name.endsWith(suffix)) {
      return decoder.decode(bytes);
    }
  }
  return null;
}

async function loadBillsFromCsvZip(
  csvUrl: string,
  session: string,
  chamberFilter: string
): Promise<NormalizedBill[]> {
  console.log(`Downloading OpenStates bulk CSV zip: ${csvUrl}`);
  const resp = await fetch(csvUrl, {
    headers: { "User-Agent": "MoYD-Legislation-Sync/2027" },
    signal: AbortSignal.timeout(30000),
  });
  if (!resp.ok) {
    throw new Error(`Failed to download CSV zip (HTTP ${resp.status})`);
  }
  const zipBytes = new Uint8Array(await resp.arrayBuffer());
  const unzipped = unzipSync(zipBytes);

  const billsCsv = findZipEntry(unzipped, "_bills.csv");
  if (!billsCsv) {
    throw new Error("CSV zip missing *_bills.csv");
  }

  const orgsCsv = findZipEntry(unzipped, "_organizations.csv");
  const orgById = new Map<string, { id: string; name: string; classification: string }>();
  const chamberOrg = new Map<string, { id: string; name: string }>();
  if (orgsCsv) {
    for (const o of parseCsv(orgsCsv)) {
      if (!o.id) continue;
      orgById.set(o.id, { id: o.id, name: o.name || "", classification: o.classification || "" });
      if (o.classification === "lower" || o.classification === "upper") {
        chamberOrg.set(o.classification, { id: o.id, name: o.name || (o.classification === "lower" ? "House" : "Senate") });
      }
    }
  }

  // Group child rows by bill_id
  const sponsorsByBill = new Map<string, any[]>();
  const sponsorsCsv = findZipEntry(unzipped, "_bill_sponsorships.csv");
  if (sponsorsCsv) {
    for (const row of parseCsv(sponsorsCsv)) {
      if (!row.bill_id) continue;
      const list = sponsorsByBill.get(row.bill_id) || [];
      list.push(row);
      sponsorsByBill.set(row.bill_id, list);
    }
  }

  const actionsByBill = new Map<string, any[]>();
  const actionsCsv = findZipEntry(unzipped, "_bill_actions.csv");
  if (actionsCsv) {
    for (const row of parseCsv(actionsCsv)) {
      if (!row.bill_id) continue;
      const list = actionsByBill.get(row.bill_id) || [];
      list.push(row);
      actionsByBill.set(row.bill_id, list);
    }
  }

  const abstractsByBill = new Map<string, any[]>();
  const abstractsCsv = findZipEntry(unzipped, "_bill_abstracts.csv");
  if (abstractsCsv) {
    for (const row of parseCsv(abstractsCsv)) {
      if (!row.bill_id) continue;
      const list = abstractsByBill.get(row.bill_id) || [];
      list.push({ abstract: row.abstract, note: row.note || "" });
      abstractsByBill.set(row.bill_id, list);
    }
  }

  const sourcesByBill = new Map<string, any[]>();
  const sourcesCsv = findZipEntry(unzipped, "_bill_sources.csv");
  if (sourcesCsv) {
    for (const row of parseCsv(sourcesCsv)) {
      if (!row.bill_id) continue;
      const list = sourcesByBill.get(row.bill_id) || [];
      list.push({ url: row.url, note: row.note || "" });
      sourcesByBill.set(row.bill_id, list);
    }
  }

  const versionLinksById = new Map<string, Array<{ url: string; media_type: string | null }>>();
  const versionLinksCsv = findZipEntry(unzipped, "_bill_version_links.csv");
  if (versionLinksCsv) {
    for (const row of parseCsv(versionLinksCsv)) {
      if (!row.version_id || !row.url) continue;
      const list = versionLinksById.get(row.version_id) || [];
      list.push({ url: row.url, media_type: row.media_type || null });
      versionLinksById.set(row.version_id, list);
    }
  }

  const versionsByBill = new Map<string, any[]>();
  const versionsCsv = findZipEntry(unzipped, "_bill_versions.csv");
  if (versionsCsv) {
    for (const row of parseCsv(versionsCsv)) {
      if (!row.bill_id) continue;
      const list = versionsByBill.get(row.bill_id) || [];
      list.push({
        id: row.id || null,
        note: row.note || "Introduced",
        date: row.date || "",
        classification: row.classification || null,
        links: versionLinksById.get(row.id) || [],
      });
      versionsByBill.set(row.bill_id, list);
    }
  }

  const docLinksById = new Map<string, Array<{ url: string; media_type: string | null }>>();
  const docLinksCsv = findZipEntry(unzipped, "_bill_document_links.csv");
  if (docLinksCsv) {
    for (const row of parseCsv(docLinksCsv)) {
      if (!row.document_id || !row.url) continue;
      const list = docLinksById.get(row.document_id) || [];
      list.push({ url: row.url, media_type: row.media_type || null });
      docLinksById.set(row.document_id, list);
    }
  }

  const docsByBill = new Map<string, any[]>();
  const docsCsv = findZipEntry(unzipped, "_bill_documents.csv");
  if (docsCsv) {
    for (const row of parseCsv(docsCsv)) {
      if (!row.bill_id) continue;
      const list = docsByBill.get(row.bill_id) || [];
      list.push({
        id: row.id || null,
        note: row.note || "Document",
        date: row.date || "",
        classification: row.classification || null,
        links: docLinksById.get(row.id) || [],
      });
      docsByBill.set(row.bill_id, list);
    }
  }

  const billRows = parseCsv(billsCsv);
  const normalized: NormalizedBill[] = [];

  for (const row of billRows) {
    const chamber = (row.organization_classification || "").trim().toLowerCase();
    if (chamberFilter !== "all" && chamber !== chamberFilter) continue;

    const orgMeta = chamberOrg.get(chamber) || MO_CHAMBER_DEFAULTS[chamber] || null;
    const rawActions = (actionsByBill.get(row.id) || [])
      .map((a: any) => {
        const org = a.organization_id ? orgById.get(a.organization_id) : null;
        return {
          id: a.id || null,
          date: a.date,
          description: a.description,
          classification: parsePythonList(a.classification),
          order: a.order ? parseInt(a.order, 10) : null,
          organization: org
            ? { id: org.id, name: org.name, classification: org.classification }
            : orgMeta
            ? { id: orgMeta.id, name: orgMeta.name, classification: chamber }
            : null,
        };
      })
      .sort((a: any, b: any) => (a.order ?? 0) - (b.order ?? 0));

    const rawSponsors = (sponsorsByBill.get(row.id) || []).map((s: any) => ({
      id: s.id || null,
      name: s.name,
      entity_type: s.entity_type || "person",
      primary: String(s.primary).toLowerCase() === "true",
      classification: s.classification || (String(s.primary).toLowerCase() === "true" ? "primary" : "cosponsor"),
      person: s.person_id ? { id: s.person_id } : null,
      organization: s.organization_id ? orgById.get(s.organization_id) || { id: s.organization_id } : null,
    }));

    const syntheticApiBill = {
      id: row.id,
      session: row.session_identifier || session,
      identifier: row.identifier,
      title: row.title,
      classification: parsePythonList(row.classification),
      subject: parsePythonList(row.subject),
      from_organization: orgMeta
        ? { id: orgMeta.id, name: orgMeta.name, classification: chamber }
        : { id: null, name: null, classification: chamber || null },
      abstracts: abstractsByBill.get(row.id) || [],
      sources: sourcesByBill.get(row.id) || [],
      sponsorships: rawSponsors,
      actions: rawActions,
      versions: versionsByBill.get(row.id) || [],
      documents: docsByBill.get(row.id) || [],
      first_action_date: rawActions[0]?.date || null,
      latest_action_date: rawActions[rawActions.length - 1]?.date || null,
      latest_action_description: rawActions[rawActions.length - 1]?.description || null,
      openstates_url: `https://openstates.org/mo/bills/${row.session_identifier || session}/${String(row.identifier || "").replace(/\s+/g, "")}/`,
    };

    normalized.push(normalizeFromApiBill(syntheticApiBill, session));
  }

  return normalized;
}

// ============================================================
// MAIN HANDLER
// ============================================================

serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: corsHeaders });
  }

  const startTime = Date.now();

  try {
    const params = await req.json().catch(() => ({}));

    const session = String(params.session || "2027");
    const mode = params.mode === "csv" ? "csv" : "api";
    const chamber = params.chamber === "lower" || params.chamber === "upper" ? params.chamber : "all";
    const updateExisting = params.update_existing === true;
    const defaultPosition = params.default_position ?? null;
    const defaultPriority = params.default_priority ?? null;

    if (mode === "csv") {
      const offset = Math.max(0, Number(params.offset ?? 0));
      const limit = Math.max(1, Math.min(500, Number(params.limit ?? 200)));

      let csvUrl: string = params.csv_url || "";
      let apiCalls = 0;
      if (!csvUrl) {
        const resolved = await resolveLatestCsvUrl(session);
        csvUrl = resolved.url;
        apiCalls += resolved.apiCalls;
      }

      const allBills = await loadBillsFromCsvZip(csvUrl, session, chamber);
      const slice = allBills.slice(offset, offset + limit);
      const stats = await persistBillBatch(slice, {
        updateExisting,
        defaultPosition,
        defaultPriority,
      });

      const duration = Date.now() - startTime;
      const nextOffset = offset + slice.length < allBills.length ? offset + slice.length : null;

      await supabase.from("legislation_sync_log").insert({
        sync_type: "session_import",
        status: stats.errors.length > 0 ? "partial" : "success",
        bills_checked: slice.length,
        bills_updated: stats.imported + stats.updated,
        new_actions_found: stats.actionsWritten,
        started_at: new Date(startTime).toISOString(),
        completed_at: new Date().toISOString(),
        duration_ms: duration,
        error_message: stats.errors.length > 0 ? `${stats.errors.length} batch errors` : null,
        error_details: {
          mode: "csv",
          session,
          chamber,
          csv_url: csvUrl,
          total_in_csv: allBills.length,
          offset,
          limit,
          imported: stats.imported,
          updated: stats.updated,
          skipped: stats.skipped,
          sponsors_written: stats.sponsorsWritten,
          documents_written: stats.documentsWritten,
          errors: stats.errors.length > 0 ? stats.errors : undefined,
        },
      });

      return new Response(
        JSON.stringify({
          success: true,
          mode: "csv",
          session,
          chamber,
          csv_url: csvUrl,
          total_in_csv: allBills.length,
          processed: slice.length,
          offset,
          limit,
          next_offset: nextOffset,
          total_imported: stats.imported,
          total_updated: stats.updated,
          total_skipped: stats.skipped,
          actions_written: stats.actionsWritten,
          sponsors_written: stats.sponsorsWritten,
          documents_written: stats.documentsWritten,
          api_calls: apiCalls,
          errors: stats.errors.length > 0 ? stats.errors : undefined,
          duration_ms: duration,
        }),
        { headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    // API MODE
    const maxPages = Math.max(1, Number(params.max_pages ?? 15));
    const startPage = Math.max(1, Number(params.start_page ?? 1));
    const sort = typeof params.sort === "string" && params.sort.trim() ? params.sort.trim() : null;
    const updatedSince = typeof params.updated_since === "string" && params.updated_since.trim()
      ? params.updated_since.trim()
      : null;

    console.log(
      `Starting API import for session=${session} chamber=${chamber} pages=${startPage}..${startPage + maxPages - 1} update_existing=${updateExisting}`
    );

    let page = startPage;
    let totalPages = 999;
    let totalItems = 0;
    let apiCalls = 0;
    let totalImported = 0;
    let totalUpdated = 0;
    let totalSkipped = 0;
    let actionsWritten = 0;
    let sponsorsWritten = 0;
    let documentsWritten = 0;
    const errors: Array<{ bill_id: string; error: string }> = [];

    while (page <= totalPages && page < startPage + maxPages) {
      const searchParams = new URLSearchParams();
      searchParams.append("jurisdiction", "mo");
      searchParams.append("session", session);
      if (chamber !== "all") {
        searchParams.append("chamber", chamber);
      }
      if (sort) {
        searchParams.append("sort", sort);
      }
      if (updatedSince) {
        searchParams.append("updated_since", updatedSince);
      }
      searchParams.append("per_page", "20");
      searchParams.append("page", String(page));
      searchParams.append("include", "sponsorships");
      searchParams.append("include", "actions");
      searchParams.append("include", "versions");
      searchParams.append("include", "documents");
      searchParams.append("include", "abstracts");
      searchParams.append("include", "sources");

      const result = await fetchOpenStates("/bills", searchParams);
      apiCalls++;

      if (!result.success) {
        if (result.rateLimited) {
          console.log("All API keys exhausted, stopping import");
          break;
        }
        throw new Error(result.error || "Failed to fetch bills");
      }

      const data = result.data;
      totalPages = data.pagination?.max_page ?? page;
      totalItems = data.pagination?.total_items ?? totalItems;
      const pageResults = Array.isArray(data.results) ? data.results : [];

      console.log(`Page ${page}/${totalPages}: ${pageResults.length} bills (total_items=${totalItems})`);

      if (pageResults.length === 0) {
        page++;
        break;
      }

      const normalized = pageResults.map((b: any) => normalizeFromApiBill(b, session));
      const stats = await persistBillBatch(normalized, {
        updateExisting,
        defaultPosition,
        defaultPriority,
      });

      totalImported += stats.imported;
      totalUpdated += stats.updated;
      totalSkipped += stats.skipped;
      actionsWritten += stats.actionsWritten;
      sponsorsWritten += stats.sponsorsWritten;
      documentsWritten += stats.documentsWritten;
      errors.push(...stats.errors);

      page++;

      if (page <= totalPages && page < startPage + maxPages) {
        await new Promise((r) => setTimeout(r, RATE_LIMIT_DELAY_MS));
      }
    }

    const duration = Date.now() - startTime;

    await supabase.from("legislation_sync_log").insert({
      sync_type: "session_import",
      status: errors.length > 0 ? "partial" : "success",
      bills_checked: totalImported + totalUpdated + totalSkipped,
      bills_updated: totalImported + totalUpdated,
      new_actions_found: actionsWritten,
      started_at: new Date(startTime).toISOString(),
      completed_at: new Date().toISOString(),
      duration_ms: duration,
      error_message: errors.length > 0 ? `${errors.length} batch errors` : null,
      error_details: {
        mode: "api",
        session,
        chamber,
        pages_processed: page - startPage,
        total_items: totalItems,
        imported: totalImported,
        updated: totalUpdated,
        skipped: totalSkipped,
        sponsors_written: sponsorsWritten,
        documents_written: documentsWritten,
        errors: errors.length > 0 ? errors : undefined,
      },
    });

    return new Response(
      JSON.stringify({
        success: true,
        mode: "api",
        session,
        chamber,
        total_items: totalItems,
        total_imported: totalImported,
        total_updated: totalUpdated,
        total_skipped: totalSkipped,
        actions_written: actionsWritten,
        sponsors_written: sponsorsWritten,
        documents_written: documentsWritten,
        pages_processed: page - startPage,
        total_pages: totalPages,
        next_page: page <= totalPages ? page : null,
        api_calls: apiCalls,
        errors: errors.length > 0 ? errors : undefined,
        duration_ms: duration,
      }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  } catch (err: any) {
    console.error("Import failed:", err);
    return new Response(
      JSON.stringify({ success: false, error: err?.message || String(err) }),
      { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  }
});