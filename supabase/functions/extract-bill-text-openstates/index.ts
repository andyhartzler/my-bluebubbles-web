// supabase/functions/extract-bill-text-openstates/index.ts
// v4 - 2027 session default, legislation_bill_documents priority (0 API calls when populated),
//      full legislation_bill_sync_status maintenance, safe legislation_bill_text_versions upsert,
//      upload-before-defer for large PDFs, and transient vs permanent error classification.

import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { extractText } from "npm:unpdf";

const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
const supabaseServiceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const supabase = createClient(supabaseUrl, supabaseServiceRoleKey);

const OPEN_STATES_BASE_URL = "https://v3.openstates.org";
const STORAGE_BUCKET = "legislation-pdfs";
const RATE_LIMIT_DELAY_MS = 1500;
const FETCH_TIMEOUT_MS = 20000;

// Size thresholds - bills exceeding these get uploaded & deferred to extract-large-bill-text
const MAX_PDF_SIZE_BYTES = 1 * 1024 * 1024; // 1 MB (prevents 546 CPU limit on dense 1-2MB omnibus bills)
const MAX_BUCKET_SIZE_BYTES = 50 * 1024 * 1024; // 50 MB bucket cap
const MAX_PAGES_QUICK_EXTRACT = 50;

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
  transient?: boolean;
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
  const maxAttempts = 10;
  let attempts = 0;

  while (attempts < maxAttempts) {
    const keyInfo = await getApiKey();
    if (!keyInfo) {
      return { success: false, error: "All API keys exhausted", rateLimited: true, transient: true };
    }

    const queryString = params ? `?${params.toString()}` : "";
    const url = `${OPEN_STATES_BASE_URL}${endpoint}${queryString}`;
    console.log(`[Key ${keyInfo.key_id}] Fetching: ${endpoint}`);

    try {
      const response = await fetch(url, {
        headers: {
          "X-API-KEY": keyInfo.api_key,
          "Accept": "application/json",
        },
        signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
      });

      if (response.status === 429) {
        await response.text().catch(() => "");
        await logApiCall(keyInfo.key_id, false, true);
        attempts++;
        continue;
      }

      if (response.status >= 500) {
        const errorText = await response.text().catch(() => "Unknown error");
        await logApiCall(keyInfo.key_id, false);
        return {
          success: false,
          error: `API error ${response.status}: ${errorText.substring(0, 200)}`,
          transient: true,
        };
      }

      if (!response.ok) {
        const errorText = await response.text().catch(() => "Unknown error");
        await logApiCall(keyInfo.key_id, false);
        return {
          success: false,
          error: `API error ${response.status}: ${errorText.substring(0, 200)}`,
          transient: false,
        };
      }

      await logApiCall(keyInfo.key_id, true);
      const data = await response.json();
      return { success: true, data: data as T, keyId: keyInfo.key_id };
    } catch (err: any) {
      if (err?.message?.includes("429")) {
        await logApiCall(keyInfo.key_id, false, true);
        attempts++;
        continue;
      }
      await logApiCall(keyInfo.key_id, false);
      return { success: false, error: err?.message || String(err), transient: true };
    }
  }

  return { success: false, error: "Exhausted all API key attempts", rateLimited: true, transient: true };
}

async function fetchBill(openstatesBillId: string): Promise<FetchResult<any>> {
  const params = new URLSearchParams();
  params.append("include", "versions");
  params.append("include", "documents");
  return fetchOpenStates(`/bills/${openstatesBillId}`, params);
}

// ============================================================
// TEXT, STORAGE & SYNC STATUS HELPERS
// ============================================================

async function hashText(text: string): Promise<string> {
  const data = new TextEncoder().encode(text);
  const hashBuffer = await crypto.subtle.digest("SHA-256", data);
  return Array.from(new Uint8Array(hashBuffer))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("")
    .substring(0, 32);
}

function countWords(text: string): number {
  return text.split(/\s+/).filter((w) => w.length > 0).length;
}

function sanitizeText(text: string): string {
  return text
    .replace(/\x00/g, "")
    .replace(/[\x01-\x08\x0B\x0C\x0E-\x1F\x7F]/g, "")
    .replace(/[\u0080-\u009F]/g, "")
    .replace(/[\uD800-\uDFFF]/g, "")
    .replace(/[\uFFFD\uFEFF]/g, "")
    .replace(/[ \t]+/g, " ")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

function getStoragePath(session: string, identifier: string, version = "introduced"): string {
  const safeIdentifier = identifier.trim().replace(/\s+/g, "-").replace(/[^a-zA-Z0-9-]/g, "");
  const safeVersion =
    version
      .replace(/[^a-zA-Z0-9]+/g, "-")
      .replace(/^-+|-+$/g, "")
      .toLowerCase()
      .substring(0, 50) || "introduced";
  return `${session}/${safeIdentifier}-${safeVersion}.pdf`;
}

function isPdfLink(url?: string | null, mediaType?: string | null): boolean {
  const mt = (mediaType || "").toLowerCase();
  const u = (url || "").toLowerCase();
  if (!u) return false;
  if (mt.includes("text/html")) return false;
  return mt.includes("application/pdf") || u.endsWith(".pdf") || u.includes(".pdf?");
}

async function updateSyncStatus(
  billId: string,
  opts: { needsTextExtract: boolean; error: string | null; extractedAt?: string | null }
): Promise<void> {
  const nowIso = new Date().toISOString();
  const payload: Record<string, any> = {
    bill_id: billId,
    needs_text_extract: opts.needsTextExtract,
    text_extract_error: opts.error ? opts.error.substring(0, 500) : null,
    updated_at: nowIso,
  };
  if (opts.extractedAt !== undefined) {
    payload.last_text_extract_at = opts.extractedAt;
  }
  const { error } = await supabase
    .from("legislation_bill_sync_status")
    .upsert(payload, { onConflict: "bill_id" });
  if (error) {
    console.error(`Failed to update legislation_bill_sync_status for ${billId}:`, error.message);
  }
}

async function saveTextVersionSafe(params: {
  billId: string;
  versionName: string;
  sourceUrl: string;
  billText: string;
  textHash: string;
  wordCount: number;
  pageCount?: number | null;
  extractionMethod: string;
}): Promise<void> {
  const nowIso = new Date().toISOString();

  // 1. Clear existing is_current flag so partial unique index (bill_id) WHERE is_current = true never collides
  const { error: resetErr } = await supabase
    .from("legislation_bill_text_versions")
    .update({ is_current: false })
    .eq("bill_id", params.billId)
    .eq("is_current", true);
  if (resetErr) {
    console.error(`Failed resetting is_current for bill ${params.billId}:`, resetErr.message);
  }

  // 2. Find existing row by (bill_id, source_url)
  const { data: existing } = await supabase
    .from("legislation_bill_text_versions")
    .select("id")
    .eq("bill_id", params.billId)
    .eq("source_url", params.sourceUrl)
    .limit(1)
    .maybeSingle();

  const row = {
    bill_id: params.billId,
    version_name: params.versionName,
    version_order: 1,
    source_url: params.sourceUrl,
    media_type: "application/pdf",
    bill_text: params.billText,
    text_hash: params.textHash,
    word_count: params.wordCount,
    page_count: params.pageCount ?? null,
    extracted_at: nowIso,
    extraction_method: params.extractionMethod,
    is_current: true,
  };

  if (existing?.id) {
    const { error: updErr } = await supabase
      .from("legislation_bill_text_versions")
      .update(row)
      .eq("id", existing.id);
    if (updErr) {
      console.error(`Failed updating legislation_bill_text_versions ${existing.id}:`, updErr.message);
    }
  } else {
    const { error: insErr } = await supabase
      .from("legislation_bill_text_versions")
      .insert(row);
    if (insErr) {
      console.error(`Failed inserting legislation_bill_text_versions for ${params.billId}:`, insErr.message);
    }
  }
}

async function uploadPdfWithRetry(storagePath: string, pdfBytes: Uint8Array): Promise<string | null> {
  for (let attempt = 1; attempt <= 2; attempt++) {
    const { error } = await supabase.storage
      .from(STORAGE_BUCKET)
      .upload(storagePath, pdfBytes, {
        contentType: "application/pdf",
        upsert: true,
      });
    if (!error) return storagePath;
    console.warn(`Storage upload attempt ${attempt} failed for ${storagePath}: ${error.message}`);
    if (attempt < 2) await new Promise((r) => setTimeout(r, 800));
  }
  return null;
}

// ============================================================
// PDF URL RESOLUTION (DOCS TABLE -> OPENSTATES CACHE -> API)
// ============================================================

interface PdfInfo {
  url: string;
  note: string;
  date: string;
  source: "documents_table" | "openstates_cache" | "openstates_api";
}

function findPdfInDocumentRows(rows: any[]): PdfInfo | null {
  if (!rows || rows.length === 0) return null;

  // Strictly prioritize document_type = 'version' over 'document', then newest document_date first
  const sorted = [...rows].sort((a, b) => {
    const typeA = a.document_type === "version" ? 0 : 1;
    const typeB = b.document_type === "version" ? 0 : 1;
    if (typeA !== typeB) return typeA - typeB;
    const dateA = a.document_date ? new Date(a.document_date).getTime() : 0;
    const dateB = b.document_date ? new Date(b.document_date).getTime() : 0;
    return dateB - dateA;
  });

  for (const row of sorted) {
    if (isPdfLink(row.primary_link, row.primary_media_type)) {
      return {
        url: row.primary_link,
        note: row.note || "Introduced",
        date: row.document_date || "",
        source: "documents_table",
      };
    }
    const links = Array.isArray(row.links) ? row.links : [];
    const pdfLink = links.find((l: any) => isPdfLink(l?.url, l?.media_type));
    if (pdfLink?.url) {
      return {
        url: pdfLink.url,
        note: row.note || "Introduced",
        date: row.document_date || "",
        source: "documents_table",
      };
    }
  }
  return null;
}

function findBestPdfUrl(
  versions: any[],
  documents: any[],
  source: "openstates_cache" | "openstates_api" = "openstates_cache"
): PdfInfo | null {
  const searchList = (items: any[]): PdfInfo | null => {
    if (!Array.isArray(items) || items.length === 0) return null;
    const sorted = [...items].sort((a, b) => {
      const dateA = a?.date ? new Date(a.date).getTime() : 0;
      const dateB = b?.date ? new Date(b.date).getTime() : 0;
      return dateB - dateA;
    });
    for (const item of sorted) {
      const links = Array.isArray(item?.links) ? item.links : [];
      const pdfLink = links.find((l: any) => isPdfLink(l?.url, l?.media_type));
      if (pdfLink?.url) {
        return {
          url: pdfLink.url,
          note: item.note || "Introduced",
          date: item.date || "",
          source,
        };
      }
    }
    return null;
  };

  // Always check bill versions FIRST so we never pick a fiscal note/witness sheet over actual bill text
  return searchList(versions) || searchList(documents);
}

// ============================================================
// PDF DOWNLOAD & EXTRACTION
// ============================================================

interface ExtractionResult {
  text: string | null;
  pdfPath: string | null;
  error?: string;
  transient?: boolean;
  deferred?: boolean;
  deferredReason?: string;
  pageCount?: number;
  sizeBytes?: number;
}

async function fetchPdfWithRetry(pdfUrl: string): Promise<{ response?: Response; error?: string; transient?: boolean }> {
  for (let attempt = 1; attempt <= 2; attempt++) {
    try {
      const response = await fetch(pdfUrl, {
        headers: {
          "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/120.0.0.0",
          "Accept": "application/pdf,*/*",
        },
        redirect: "follow",
        signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
      });

      if (response.status >= 500 || response.status === 429) {
        await response.text().catch(() => "");
        if (attempt < 2) {
          await new Promise((r) => setTimeout(r, 1200));
          continue;
        }
        return { error: `HTTP ${response.status}`, transient: true };
      }

      if (!response.ok) {
        await response.text().catch(() => "");
        return { error: `HTTP ${response.status}`, transient: false };
      }

      return { response };
    } catch (e: any) {
      if (attempt < 2) {
        await new Promise((r) => setTimeout(r, 1200));
        continue;
      }
      return { error: `Download failed: ${e?.message || String(e)}`, transient: true };
    }
  }
  return { error: "Download failed after retries", transient: true };
}

async function downloadAndExtractPdf(
  pdfUrl: string,
  storagePath: string,
  skipLargeFiles = true
): Promise<ExtractionResult> {
  console.log(`Downloading PDF: ${pdfUrl}`);

  const fetched = await fetchPdfWithRetry(pdfUrl);
  if (!fetched.response) {
    return {
      text: null,
      pdfPath: null,
      error: fetched.error || "Download failed",
      transient: fetched.transient,
    };
  }

  try {
    const pdfBuffer = await fetched.response.arrayBuffer();
    const pdfBytes = new Uint8Array(pdfBuffer);
    const sizeBytes = pdfBytes.length;

    if (sizeBytes < 5) {
      return { text: null, pdfPath: null, error: "Not a valid PDF", transient: false, sizeBytes };
    }

    const header = String.fromCharCode(...pdfBytes.slice(0, 5));
    if (!header.startsWith("%PDF-")) {
      return { text: null, pdfPath: null, error: "Not a valid PDF", transient: false, sizeBytes };
    }

    if (sizeBytes > MAX_BUCKET_SIZE_BYTES) {
      return {
        text: null,
        pdfPath: null,
        error: `PDF size ${(sizeBytes / 1024 / 1024).toFixed(2)}MB exceeds 50MB bucket cap`,
        transient: false,
        sizeBytes,
      };
    }

    // Upload PDF to storage BEFORE any size/page deferral so extract-large-bill-text always has current_bill_pdf_path
    console.log(`Uploading to storage: ${storagePath} (${sizeBytes} bytes)`);
    const uploadedPath = await uploadPdfWithRetry(storagePath, pdfBytes);

    if (skipLargeFiles && sizeBytes > MAX_PDF_SIZE_BYTES) {
      const sizeMB = (sizeBytes / 1024 / 1024).toFixed(2);
      console.log(`Deferring large PDF (${sizeMB}MB) to extract-large-bill-text`);
      return {
        text: null,
        pdfPath: uploadedPath,
        deferred: true,
        deferredReason: `PDF size ${sizeMB}MB exceeds ${MAX_PDF_SIZE_BYTES / 1024 / 1024}MB threshold`,
        sizeBytes,
      };
    }

    const { text, totalPages } = await extractText(pdfBuffer, { mergePages: true });

    if (skipLargeFiles && totalPages > MAX_PAGES_QUICK_EXTRACT) {
      console.log(`Deferring ${totalPages}-page PDF to extract-large-bill-text`);
      return {
        text: null,
        pdfPath: uploadedPath,
        deferred: true,
        deferredReason: `PDF has ${totalPages} pages, exceeds ${MAX_PAGES_QUICK_EXTRACT} page threshold`,
        pageCount: totalPages,
        sizeBytes,
      };
    }

    if (!text || text.trim().length < 50) {
      return {
        text: null,
        pdfPath: uploadedPath,
        error: "No text in PDF",
        transient: false,
        pageCount: totalPages,
        sizeBytes,
      };
    }

    const cleanText = sanitizeText(text);
    console.log(`Extracted ${cleanText.length} chars from ${totalPages} pages`);
    return {
      text: cleanText,
      pdfPath: uploadedPath,
      pageCount: totalPages,
      sizeBytes,
    };
  } catch (e: any) {
    console.error("PDF extraction error:", e);
    return {
      text: null,
      pdfPath: null,
      error: `Extraction failed: ${e?.message || String(e)}`,
      transient: true,
    };
  }
}

function buildDeferredUpdate(
  reason: string,
  options: {
    sizeBytes?: number;
    pageCount?: number;
    pdfPath?: string | null;
    textUrl?: string;
    textVersion?: string;
  } = {}
) {
  const update: Record<string, any> = {
    text_extraction_deferred: true,
    text_extraction_deferred_reason: reason,
    text_extraction_status: "pending",
    text_extraction_pages_processed: 0,
    text_extraction_total_pages: options.pageCount || null,
    text_extraction_attempts: 0,
    text_extraction_started_at: null,
    text_extraction_last_chunk_at: null,
    sync_error: null,
  };
  if (options.sizeBytes !== undefined) update.pdf_size_bytes = options.sizeBytes;
  if (options.pageCount !== undefined) update.pdf_page_count = options.pageCount;
  if (options.pdfPath !== undefined) update.current_bill_pdf_path = options.pdfPath;
  if (options.textUrl) update.current_bill_text_url = options.textUrl;
  if (options.textVersion) update.current_bill_text_version = options.textVersion;
  return update;
}

// ============================================================
// MAIN HANDLER
// ============================================================

serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: corsHeaders });
  }

  if (req.method !== "POST") {
    return new Response("Method not allowed", { status: 405, headers: corsHeaders });
  }

  try {
    const body = await req.json().catch(() => ({}));
    const {
      bill_id,
      bill_ids,
      session,
      force = false,
      limit = 10,
      skip_large_files = true,
      process_deferred = false,
      use_api_fallback = true,
    } = body;

    const targetSession = String(session || "2027");
    const selectCols =
      "id, openstates_bill_id, bill_identifier, session, current_bill_text_hash, current_bill_pdf_path, openstates_data, text_extraction_deferred, text_extraction_status";

    let billsToProcess: any[] = [];

    if (bill_id) {
      const { data, error } = await supabase
        .from("legislation_tracked_bills")
        .select(selectCols)
        .eq("id", bill_id)
        .single();
      if (error) throw error;
      billsToProcess = [data];
    } else if (bill_ids && Array.isArray(bill_ids) && bill_ids.length > 0) {
      const { data, error } = await supabase
        .from("legislation_tracked_bills")
        .select(selectCols)
        .in("id", bill_ids);
      if (error) throw error;
      billsToProcess = data || [];
    } else if (process_deferred) {
      const { data, error } = await supabase
        .from("legislation_tracked_bills")
        .select(selectCols)
        .eq("session", targetSession)
        .eq("text_extraction_deferred", true)
        .limit(limit);
      if (error) throw error;
      billsToProcess = data || [];
    } else if (force) {
      const { data, error } = await supabase
        .from("legislation_tracked_bills")
        .select(selectCols)
        .eq("session", targetSession)
        .limit(limit);
      if (error) throw error;
      billsToProcess = data || [];
    } else {
      // Normal session mode: use M1 parameterized RPC get_bills_for_text_extract(p_limit, p_session)
      const { data: rpcRows, error: rpcError } = await supabase.rpc("get_bills_for_text_extract", {
        p_limit: limit,
        p_session: targetSession,
      });
      if (rpcError) throw rpcError;

      const candidateIds = (rpcRows || []).map((r: any) => r.bill_id).filter(Boolean);
      if (candidateIds.length > 0) {
        const { data: hydrated, error: hydrateError } = await supabase
          .from("legislation_tracked_bills")
          .select(selectCols)
          .in("id", candidateIds);
        if (hydrateError) throw hydrateError;

        const byId = new Map<string, any>((hydrated || []).map((b: any) => [b.id, b]));
        billsToProcess = candidateIds
          .map((id: string) => byId.get(id))
          .filter((b: any) => b && b.text_extraction_deferred !== true && b.text_extraction_status !== "in_progress");
      }
    }

    // Pre-fetch legislation_bill_documents for all bills in batch (1 query, 0 OpenStates API calls)
    const docsByBill = new Map<string, any[]>();
    if (billsToProcess.length > 0) {
      const { data: docRows } = await supabase
        .from("legislation_bill_documents")
        .select("bill_id, document_type, note, document_date, primary_link, primary_media_type, links")
        .in(
          "bill_id",
          billsToProcess.map((b) => b.id)
        );
      for (const row of docRows || []) {
        const list = docsByBill.get(row.bill_id) || [];
        list.push(row);
        docsByBill.set(row.bill_id, list);
      }
    }

    console.log(
      `Processing ${billsToProcess.length} bills (session=${targetSession}, skip_large=${skip_large_files}, use_api_fallback=${use_api_fallback})`
    );

    const results = {
      session: targetSession,
      processed: 0,
      extracted: 0,
      skipped: 0,
      failed: 0,
      deferred: 0,
      pdfs_stored: 0,
      api_calls: 0,
      errors: [] as Array<{ bill_identifier: string; error: string }>,
      deferred_bills: [] as Array<{ bill_identifier: string; reason: string }>,
    };

    for (const bill of billsToProcess) {
      results.processed++;

      try {
        // Priority 1: legislation_bill_documents
        let pdfInfo = findPdfInDocumentRows(docsByBill.get(bill.id) || []);

        // Priority 2: cached openstates_data (versions first, then documents)
        if (!pdfInfo && (bill.openstates_data?.versions || bill.openstates_data?.documents)) {
          pdfInfo = findBestPdfUrl(bill.openstates_data.versions, bill.openstates_data.documents, "openstates_cache");
        }

        // Priority 3: OpenStates API fallback (only if enabled)
        if (!pdfInfo && use_api_fallback) {
          if (!bill.openstates_bill_id) {
            await supabase
              .from("legislation_tracked_bills")
              .update({ sync_error: "No OpenStates bill ID" })
              .eq("id", bill.id);
            await updateSyncStatus(bill.id, {
              needsTextExtract: false,
              error: "No OpenStates bill ID",
            });
            results.failed++;
            results.errors.push({ bill_identifier: bill.bill_identifier, error: "No OpenStates bill ID" });
            continue;
          }

          console.log(`Fetching bill details from OpenStates API for ${bill.bill_identifier}...`);
          const fetchResult = await fetchBill(bill.openstates_bill_id);
          results.api_calls++;

          if (!fetchResult.success) {
            if (fetchResult.transient) {
              await updateSyncStatus(bill.id, {
                needsTextExtract: true,
                error: fetchResult.error || "Transient API error",
              });
            } else {
              await supabase
                .from("legislation_tracked_bills")
                .update({ sync_error: (fetchResult.error || "API fetch failed").substring(0, 500) })
                .eq("id", bill.id);
              await updateSyncStatus(bill.id, {
                needsTextExtract: false,
                error: fetchResult.error || "API fetch failed",
              });
            }
            results.failed++;
            results.errors.push({
              bill_identifier: bill.bill_identifier,
              error: fetchResult.error || "API fetch failed",
            });
            await new Promise((r) => setTimeout(r, RATE_LIMIT_DELAY_MS));
            continue;
          }

          const billData = fetchResult.data;
          pdfInfo = findBestPdfUrl(billData.versions, billData.documents, "openstates_api");

          await supabase
            .from("legislation_tracked_bills")
            .update({ openstates_data: billData })
            .eq("id", bill.id);

          await new Promise((r) => setTimeout(r, RATE_LIMIT_DELAY_MS));
        }

        if (!pdfInfo) {
          const reason = "No PDF in versions or documents";
          await supabase
            .from("legislation_tracked_bills")
            .update({ sync_error: reason })
            .eq("id", bill.id);
          await updateSyncStatus(bill.id, { needsTextExtract: false, error: reason });
          results.failed++;
          results.errors.push({ bill_identifier: bill.bill_identifier, error: reason });
          continue;
        }

        const storagePath = getStoragePath(bill.session, bill.bill_identifier, pdfInfo.note);
        const extractResult = await downloadAndExtractPdf(pdfInfo.url, storagePath, skip_large_files);
        const nowIso = new Date().toISOString();

        // Path 3: Deferred large PDF (already uploaded to legislation-pdfs)
        if (extractResult.deferred) {
          const deferredUpdate = buildDeferredUpdate(extractResult.deferredReason || "Large file", {
            sizeBytes: extractResult.sizeBytes,
            pageCount: extractResult.pageCount,
            pdfPath: extractResult.pdfPath,
            textUrl: pdfInfo.url,
            textVersion: pdfInfo.note,
          });

          await supabase
            .from("legislation_tracked_bills")
            .update(deferredUpdate)
            .eq("id", bill.id);

          await updateSyncStatus(bill.id, {
            needsTextExtract: false,
            error: null,
            extractedAt: nowIso,
          });

          results.deferred++;
          results.deferred_bills.push({
            bill_identifier: bill.bill_identifier,
            reason: extractResult.deferredReason || "Large file",
          });
          if (extractResult.pdfPath) results.pdfs_stored++;
          continue;
        }

        // Path 4 & 5: Failed extraction (permanent vs transient)
        if (!extractResult.text || extractResult.text.length < 100) {
          const reason = extractResult.error || "Could not extract text";
          if (extractResult.transient) {
            await updateSyncStatus(bill.id, { needsTextExtract: true, error: reason });
          } else {
            await supabase
              .from("legislation_tracked_bills")
              .update({ sync_error: reason.substring(0, 500) })
              .eq("id", bill.id);
            await updateSyncStatus(bill.id, { needsTextExtract: false, error: reason });
          }
          results.failed++;
          results.errors.push({ bill_identifier: bill.bill_identifier, error: reason });
          continue;
        }

        const textHash = await hashText(extractResult.text);

        // Path 2: Already extracted / unchanged hash
        if (!force && bill.current_bill_text_hash === textHash && bill.current_bill_pdf_path) {
          await updateSyncStatus(bill.id, {
            needsTextExtract: false,
            error: null,
            extractedAt: nowIso,
          });
          results.skipped++;
          continue;
        }

        // Path 1: Successful extraction
        const wordCount = countWords(extractResult.text);
        const { error: updateError } = await supabase
          .from("legislation_tracked_bills")
          .update({
            current_bill_text: extractResult.text,
            current_bill_text_version: pdfInfo.note,
            current_bill_text_url: pdfInfo.url,
            current_bill_text_hash: textHash,
            current_bill_text_extracted_at: nowIso,
            current_bill_text_word_count: wordCount,
            current_bill_pdf_path: extractResult.pdfPath,
            pdf_size_bytes: extractResult.sizeBytes,
            pdf_page_count: extractResult.pageCount,
            text_extraction_deferred: false,
            text_extraction_deferred_reason: null,
            text_extraction_status: "completed",
            sync_error: null,
          })
          .eq("id", bill.id);

        if (updateError) throw updateError;

        await saveTextVersionSafe({
          billId: bill.id,
          versionName: pdfInfo.note,
          sourceUrl: pdfInfo.url,
          billText: extractResult.text,
          textHash,
          wordCount,
          pageCount: extractResult.pageCount,
          extractionMethod: pdfInfo.source === "documents_table" ? "unpdf-documents" : "openstates-api",
        });

        await updateSyncStatus(bill.id, {
          needsTextExtract: false,
          error: null,
          extractedAt: nowIso,
        });

        console.log(`✓ ${bill.bill_identifier}: ${wordCount} words (${pdfInfo.note}, via ${pdfInfo.source})`);
        results.extracted++;
        if (extractResult.pdfPath) results.pdfs_stored++;
      } catch (e: any) {
        const msg = e?.message || String(e);
        console.error(`Error ${bill.bill_identifier}:`, msg);
        await updateSyncStatus(bill.id, { needsTextExtract: true, error: msg });
        results.failed++;
        results.errors.push({ bill_identifier: bill.bill_identifier, error: msg });
      }
    }

    return new Response(
      JSON.stringify({ success: true, ...results }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  } catch (err: any) {
    console.error("Error:", err);
    return new Response(
      JSON.stringify({ error: err?.message || String(err) }),
      { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  }
});