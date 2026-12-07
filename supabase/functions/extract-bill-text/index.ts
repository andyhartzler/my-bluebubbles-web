// supabase/functions/extract-bill-text/index.ts
// Downloads bill PDFs directly from Missouri Legislature (documents.house.mo.gov XML LR lookup + senate.mo.gov)
// or legislation_bill_documents, stores in Supabase Storage, extracts text, and maintains sync_status.

import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { extractText } from "npm:unpdf";

const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
const supabaseServiceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const supabase = createClient(supabaseUrl, supabaseServiceRoleKey);

const STORAGE_BUCKET = "legislation-pdfs";
const FETCH_TIMEOUT_MS = 20000;

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-cron-secret",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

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

function parseBillIdentifier(identifier: string): { chamber: "house" | "senate"; type: string; number: string } | null {
  const match = identifier.trim().match(/^(H|S)(B|JR|CR|R)\s*(\d+)$/i);
  if (!match) return null;
  return {
    chamber: match[1].toUpperCase() === "H" ? "house" : "senate",
    type: match[1].toUpperCase() + match[2].toUpperCase(),
    number: match[3],
  };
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
  if (!u || mt.includes("text/html")) return false;
  return mt.includes("application/pdf") || u.endsWith(".pdf") || u.includes(".pdf?");
}

async function fetchWithRetry(url: string, accept: string): Promise<Response | null> {
  for (let attempt = 1; attempt <= 2; attempt++) {
    try {
      const response = await fetch(url, {
        headers: {
          "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/120.0.0.0",
          "Accept": accept,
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
        return null;
      }
      return response;
    } catch {
      if (attempt < 2) {
        await new Promise((r) => setTimeout(r, 1200));
        continue;
      }
      return null;
    }
  }
  return null;
}

// Resolve official PDF URL: (1) legislation_bill_documents, (2) MO House XML LR-number lookup, (3) MO Senate intro PDF
async function resolvePdfUrl(bill: {
  id: string;
  bill_identifier: string;
  session: string;
}): Promise<{ url: string; versionName: string } | null> {
  // 1. Check legislation_bill_documents first (version PDFs prioritized over general documents)
  const { data: docs } = await supabase
    .from("legislation_bill_documents")
    .select("document_type, note, document_date, primary_link, primary_media_type, links")
    .eq("bill_id", bill.id);

  if (docs && docs.length > 0) {
    const sorted = [...docs].sort((a, b) => {
      const tA = a.document_type === "version" ? 0 : 1;
      const tB = b.document_type === "version" ? 0 : 1;
      if (tA !== tB) return tA - tB;
      const dA = a.document_date ? new Date(a.document_date).getTime() : 0;
      const dB = b.document_date ? new Date(b.document_date).getTime() : 0;
      return dB - dA;
    });

    for (const d of sorted) {
      if (isPdfLink(d.primary_link, d.primary_media_type)) {
        return { url: d.primary_link, versionName: d.note || "Introduced" };
      }
      const links = Array.isArray(d.links) ? d.links : [];
      const found = links.find((l: any) => isPdfLink(l?.url, l?.media_type));
      if (found?.url) {
        return { url: found.url, versionName: d.note || "Introduced" };
      }
    }
  }

  const parsed = parseBillIdentifier(bill.bill_identifier);
  if (!parsed) return null;

  const yearNum = parseInt(bill.session, 10);
  if (Number.isNaN(yearNum)) return null;
  const yy = String(yearNum).slice(-2); // 2027 -> "27", 2026 -> "26"

  // 2. House fallback via official no-WAF XML feed: documents.house.mo.gov/xml/${yy}1-${type}${num}.xml
  if (parsed.chamber === "house") {
    const xmlUrl = `https://documents.house.mo.gov/xml/${yy}1-${parsed.type}${parsed.number}.xml`;
    const xmlResp = await fetchWithRetry(xmlUrl, "application/xml,text/xml,*/*");
    if (xmlResp && xmlResp.ok) {
      const xml = await xmlResp.text();
      // Prefer direct BillTextLink / hlrbillspdf URL from XML
      const directPdfMatch = xml.match(/https:\/\/documents\.house\.mo\.gov\/billtracking\/bills\d+\/hlrbillspdf\/[^<\s"']+\.pdf/i);
      if (directPdfMatch) {
        return { url: directPdfMatch[0], versionName: "Introduced" };
      }
      const billTextLinkMatch = xml.match(/<BillTextLink>\s*([^<]+?)\s*<\/BillTextLink>/i);
      if (billTextLinkMatch && billTextLinkMatch[1].toLowerCase().includes(".pdf")) {
        const cleanUrl = billTextLinkMatch[1].replace(/^http:\/\//i, "https://").replace(/^https:\/\/www\.house\.mo\.gov/i, "https://documents.house.mo.gov");
        return { url: cleanUrl, versionName: "Introduced" };
      }
      const lrMatch = xml.match(/<LRNumber>\s*([^<]+?)\s*<\/LRNumber>/i);
      if (lrMatch) {
        const lr = lrMatch[1].trim();
        return {
          url: `https://documents.house.mo.gov/billtracking/bills${yy}1/hlrbillspdf/${lr}.pdf`,
          versionName: "Introduced",
        };
      }
    }
    return null;
  }

  // 3. Senate fallback: https://www.senate.mo.gov/${yy}info/pdf-bill/intro/${type}${num}.pdf
  return {
    url: `https://www.senate.mo.gov/${yy}info/pdf-bill/intro/${parsed.type}${parsed.number}.pdf`,
    versionName: "Introduced",
  };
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
    console.error(`Failed updating legislation_bill_sync_status for ${billId}:`, error.message);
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
}): Promise<void> {
  const nowIso = new Date().toISOString();

  await supabase
    .from("legislation_bill_text_versions")
    .update({ is_current: false })
    .eq("bill_id", params.billId)
    .eq("is_current", true);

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
    extraction_method: "unpdf",
    is_current: true,
  };

  if (existing?.id) {
    await supabase.from("legislation_bill_text_versions").update(row).eq("id", existing.id);
  } else {
    await supabase.from("legislation_bill_text_versions").insert(row);
  }
}

async function processPdf(
  pdfUrl: string,
  storagePath: string
): Promise<{
  text: string | null;
  pdfPath: string | null;
  sizeBytes?: number;
  pageCount?: number;
  error?: string;
  transient?: boolean;
}> {
  console.log(`Downloading PDF: ${pdfUrl}`);
  const response = await fetchWithRetry(pdfUrl, "application/pdf,*/*");

  if (!response) {
    return { text: null, pdfPath: null, error: "Download timeout or 5xx", transient: true };
  }
  if (!response.ok) {
    await response.text().catch(() => "");
    return { text: null, pdfPath: null, error: `HTTP ${response.status}`, transient: false };
  }

  const pdfBuffer = await response.arrayBuffer();
  const pdfBytes = new Uint8Array(pdfBuffer);
  const sizeBytes = pdfBytes.length;

  const header = sizeBytes >= 5 ? String.fromCharCode(...pdfBytes.slice(0, 5)) : "";
  if (!header.startsWith("%PDF-")) {
    return { text: null, pdfPath: null, error: "Not a valid PDF file", transient: false, sizeBytes };
  }

  let uploadedPath: string | null = null;
  for (let attempt = 1; attempt <= 2; attempt++) {
    const { error: uploadError } = await supabase.storage
      .from(STORAGE_BUCKET)
      .upload(storagePath, pdfBytes, {
        contentType: "application/pdf",
        upsert: true,
      });
    if (!uploadError) {
      uploadedPath = storagePath;
      break;
    }
    console.warn(`Storage upload attempt ${attempt} failed for ${storagePath}:`, uploadError.message);
    if (attempt < 2) await new Promise((r) => setTimeout(r, 800));
  }

  try {
    const { text, totalPages } = await extractText(pdfBuffer, { mergePages: true });
    if (!text || text.trim().length < 50) {
      return {
        text: null,
        pdfPath: uploadedPath,
        sizeBytes,
        pageCount: totalPages,
        error: "No text in PDF",
        transient: false,
      };
    }

    const cleanText = sanitizeText(text);
    console.log(`Extracted ${cleanText.length} chars from ${totalPages} pages`);
    return {
      text: cleanText,
      pdfPath: uploadedPath,
      sizeBytes,
      pageCount: totalPages,
    };
  } catch (e: any) {
    console.error("PDF extraction error:", e);
    return {
      text: null,
      pdfPath: uploadedPath,
      sizeBytes,
      error: `Extraction failed: ${e?.message || String(e)}`,
      transient: true,
    };
  }
}

serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: corsHeaders });
  }

  if (req.method !== "POST") {
    return new Response("Method not allowed", { status: 405, headers: corsHeaders });
  }

  try {
    const body = await req.json().catch(() => ({}));
    const { bill_id, bill_ids, session, force = false, limit = 10 } = body;
    const targetSession = String(session || "2027");

    let billsToProcess: any[] = [];
    const selectCols = "id, bill_identifier, session, current_bill_text_hash, current_bill_pdf_path";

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
    } else {
      let query = supabase
        .from("legislation_tracked_bills")
        .select(selectCols)
        .eq("session", targetSession);

      if (!force) {
        query = query.is("current_bill_text", null).is("sync_error", null);
      }

      const { data, error } = await query.limit(limit);
      if (error) throw error;
      billsToProcess = data || [];
    }

    console.log(`Processing ${billsToProcess.length} bills (session=${targetSession})`);

    const results = {
      session: targetSession,
      processed: 0,
      extracted: 0,
      skipped: 0,
      failed: 0,
      pdfs_stored: 0,
      errors: [] as Array<{ bill_identifier: string; error: string }>,
    };

    for (const bill of billsToProcess) {
      results.processed++;

      try {
        const resolved = await resolvePdfUrl(bill);
        if (!resolved) {
          const reason = "PDF URL could not be resolved";
          await supabase
            .from("legislation_tracked_bills")
            .update({ sync_error: reason })
            .eq("id", bill.id);
          await updateSyncStatus(bill.id, { needsTextExtract: false, error: reason });
          results.failed++;
          results.errors.push({ bill_identifier: bill.bill_identifier, error: reason });
          continue;
        }

        const storagePath = getStoragePath(bill.session, bill.bill_identifier, resolved.versionName);
        const { text, pdfPath, sizeBytes, pageCount, error, transient } = await processPdf(resolved.url, storagePath);
        const nowIso = new Date().toISOString();

        if (!text || text.length < 100) {
          const reason = error || "PDF not available yet";
          if (transient) {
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

        const textHash = await hashText(text);

        if (!force && bill.current_bill_text_hash === textHash && bill.current_bill_pdf_path) {
          await updateSyncStatus(bill.id, { needsTextExtract: false, error: null, extractedAt: nowIso });
          results.skipped++;
          continue;
        }

        const wordCount = countWords(text);
        const { error: updateError } = await supabase
          .from("legislation_tracked_bills")
          .update({
            current_bill_text: text,
            current_bill_text_version: resolved.versionName,
            current_bill_text_url: resolved.url,
            current_bill_text_hash: textHash,
            current_bill_text_extracted_at: nowIso,
            current_bill_text_word_count: wordCount,
            current_bill_pdf_path: pdfPath,
            pdf_size_bytes: sizeBytes ?? null,
            pdf_page_count: pageCount ?? null,
            text_extraction_deferred: false,
            text_extraction_deferred_reason: null,
            text_extraction_status: "completed",
            sync_error: null,
          })
          .eq("id", bill.id);

        if (updateError) throw updateError;

        await saveTextVersionSafe({
          billId: bill.id,
          versionName: resolved.versionName,
          sourceUrl: resolved.url,
          billText: text,
          textHash,
          wordCount,
          pageCount,
        });

        await updateSyncStatus(bill.id, { needsTextExtract: false, error: null, extractedAt: nowIso });

        console.log(`✓ ${bill.bill_identifier}: ${wordCount} words, PDF: ${pdfPath ? "stored" : "failed"}`);
        results.extracted++;
        if (pdfPath) results.pdfs_stored++;

        await new Promise((r) => setTimeout(r, 250));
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