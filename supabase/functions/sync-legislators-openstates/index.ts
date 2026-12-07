// supabase/functions/sync-legislators-openstates/index.ts
// Syncs Missouri legislators from OpenStates v3 /people using the 10-key API orchestrator.
// Non-destructive upsert compatible with M1's partial unique index (chamber, district) WHERE is_current = true.
// Supports { dry_run: true } for safe zero-mutation verification.

import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
const supabaseServiceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const supabase = createClient(supabaseUrl, supabaseServiceRoleKey);

const OPEN_STATES_BASE_URL = "https://v3.openstates.org";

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

async function fetchOpenStatesPeople(
  chamber: "upper" | "lower",
  page: number
): Promise<{ results: any[]; hasMore: boolean; apiCalls: number }> {
  const maxAttempts = 10;
  let attempts = 0;
  let apiCalls = 0;

  while (attempts < maxAttempts) {
    const keyInfo = await getApiKey();
    if (!keyInfo) {
      throw new Error("All OpenStates API keys exhausted or rate limited");
    }

    const url = new URL(`${OPEN_STATES_BASE_URL}/people`);
    url.searchParams.set("jurisdiction", "mo");
    url.searchParams.set("org_classification", chamber);
    url.searchParams.append("include", "offices");
    url.searchParams.append("include", "links");
    url.searchParams.append("include", "sources");
    url.searchParams.set("page", String(page));
    url.searchParams.set("per_page", "50");

    console.log(`[Key ${keyInfo.key_id}/${keyInfo.key_name}] Fetching OpenStates /people (${chamber} page ${page})`);
    apiCalls++;

    const response = await fetch(url.toString(), {
      headers: {
        "X-API-KEY": keyInfo.api_key,
        "Accept": "application/json",
      },
      signal: AbortSignal.timeout(20000),
    });

    if (response.status === 429) {
      await response.text().catch(() => "");
      await logApiCall(keyInfo.key_id, false, true);
      attempts++;
      continue;
    }

    if (!response.ok) {
      const errText = await response.text().catch(() => "");
      await logApiCall(keyInfo.key_id, false);
      throw new Error(`OpenStates API error ${response.status}: ${errText.substring(0, 200)}`);
    }

    await logApiCall(keyInfo.key_id, true);
    const data = await response.json();
    return {
      results: Array.isArray(data.results) ? data.results : [],
      hasMore: (data.pagination?.max_page ?? 1) > page,
      apiCalls,
    };
  }

  throw new Error("Exhausted all OpenStates API key attempts due to rate limits");
}

// ============================================================
// NORMALIZATION & URL CLASSIFICATION HELPERS
// ============================================================

function normalizeDistrict(raw: unknown): string | null {
  if (raw === null || raw === undefined) return null;
  const s = String(raw).trim();
  if (!s) return null;
  if (/^\d+$/.test(s)) return String(parseInt(s, 10));
  const stripped = s.replace(/^0+(?=\d)/, "");
  return /^\d+$/.test(stripped) ? stripped : null;
}

function normalizeParty(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const s = raw.trim();
  if (!s) return null;
  if (/democrat/i.test(s)) return "Democratic";
  if (/republican/i.test(s)) return "Republican";
  if (/independent/i.test(s)) return "Independent";
  return s;
}

function cleanContentType(raw: string | null): { contentType: string; ext: string } {
  const ct = (raw || "image/jpeg").split(";")[0].trim().toLowerCase();
  if (ct === "image/png") return { contentType: "image/png", ext: "png" };
  if (ct === "image/webp") return { contentType: "image/webp", ext: "webp" };
  return { contentType: "image/jpeg", ext: "jpg" };
}

function buildPublicPhotoUrl(storagePath: string): string {
  return `${supabaseUrl}/storage/v1/object/public/legislator-photos/${storagePath}`;
}

function rewritePhotoUrl(rawUrl: string | null | undefined): string | null {
  if (!rawUrl) return null;
  const u = rawUrl.trim();
  if (!u) return null;
  // OpenStates stores house.mo.gov/MemberPhoto.aspx which returns 403 WAF; images.house.mo.gov works directly.
  return u.replace(/^https?:\/\/(?:www\.)?house\.mo\.gov\/MemberPhoto\.aspx/i, "https://images.house.mo.gov/MemberPhoto.aspx");
}

function cleanUrl(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  if (!/^https?:\/\/\S+$/i.test(trimmed)) return null;
  try {
    const parsed = new URL(trimmed);
    return parsed.toString();
  } catch {
    return null;
  }
}

function extractSocialHandle(urlStr: string, platform: "twitter" | "instagram" | "tiktok" | "bluesky"): string | null {
  try {
    const u = new URL(urlStr);
    const segments = u.pathname.split("/").filter(Boolean);
    if (segments.length === 0) return null;
    if (platform === "twitter") {
      const first = segments[0].replace(/^@/, "");
      if (["share", "intent", "home", "search", "hashtag", "i"].includes(first.toLowerCase())) return null;
      return first || null;
    }
    if (platform === "instagram") {
      const first = segments[0].replace(/^@/, "");
      if (["p", "reel", "explore", "accounts", "stories", "share"].includes(first.toLowerCase())) return null;
      return first || null;
    }
    if (platform === "tiktok") {
      const first = segments[0].replace(/^@/, "");
      if (!first || ["discover", "tag", "music"].includes(first.toLowerCase())) return null;
      return first;
    }
    if (platform === "bluesky") {
      if (segments[0] === "profile" && segments[1]) return segments[1].replace(/^@/, "");
      return null;
    }
  } catch {
    return null;
  }
  return null;
}

const EXCLUDED_WEBSITE_HOSTS = new Set([
  "house.mo.gov",
  "www.house.mo.gov",
  "documents.house.mo.gov",
  "senate.mo.gov",
  "www.senate.mo.gov",
  "ballotpedia.org",
  "www.ballotpedia.org",
  "wikipedia.org",
  "en.wikipedia.org",
  "votesmart.org",
  "justfacts.votesmart.org",
  "openstates.org",
  "www.openstates.org",
  "linkedin.com",
  "www.linkedin.com",
  "twitter.com",
  "www.twitter.com",
  "x.com",
  "www.x.com",
  "facebook.com",
  "www.facebook.com",
  "m.facebook.com",
  "instagram.com",
  "www.instagram.com",
  "bsky.app",
  "tiktok.com",
  "www.tiktok.com",
  "youtube.com",
  "www.youtube.com",
  "youtu.be",
]);

function classifyUrls(
  chamber: "upper" | "lower",
  links: Array<{ url?: string; note?: string }> = [],
  sources: Array<{ url?: string; note?: string }> = []
) {
  const allUrls: string[] = [];
  for (const item of [...links, ...sources]) {
    const cleaned = cleanUrl(item?.url);
    if (cleaned && !allUrls.includes(cleaned)) allUrls.push(cleaned);
  }

  let legislatureUrl: string | null = null;
  let ballotpediaUrl: string | null = null;
  let linkedin: string | null = null;
  let twitter: string | null = null;
  let facebook: string | null = null;
  let instagram: string | null = null;
  let bluesky: string | null = null;
  let tiktok: string | null = null;
  let youtube: string | null = null;
  let websiteUrl: string | null = null;

  for (const urlStr of allUrls) {
    let host = "";
    let pathname = "";
    let search = "";
    try {
      const u = new URL(urlStr);
      host = u.hostname.toLowerCase();
      pathname = u.pathname;
      search = u.search;
    } catch {
      continue;
    }

    // Valid chamber-specific legislature_url (strictly reject legacy 404 /Senators/Member/\d+ and cross-chamber URLs)
    if (chamber === "upper" && (host === "senate.mo.gov" || host === "www.senate.mo.gov")) {
      if (/\/Senators\/Member$/i.test(pathname) && /[?&]id=\d+/i.test(search)) {
        legislatureUrl = legislatureUrl || urlStr;
      }
      continue;
    }
    if (chamber === "lower" && (host === "house.mo.gov" || host === "www.house.mo.gov")) {
      if (/MemberDetails\.aspx/i.test(pathname)) {
        legislatureUrl = legislatureUrl || urlStr;
      }
      continue;
    }

    if (host.endsWith("ballotpedia.org")) {
      ballotpediaUrl = ballotpediaUrl || urlStr;
      continue;
    }
    if (host.endsWith("linkedin.com") && pathname.includes("/in/")) {
      linkedin = linkedin || urlStr.split("?")[0];
      continue;
    }
    if (host === "twitter.com" || host === "www.twitter.com" || host === "x.com" || host === "www.x.com") {
      twitter = twitter || extractSocialHandle(urlStr, "twitter");
      continue;
    }
    if (host.endsWith("facebook.com") && !pathname.includes("sharer")) {
      facebook = facebook || urlStr.split("?")[0];
      continue;
    }
    if (host.endsWith("instagram.com")) {
      instagram = instagram || extractSocialHandle(urlStr, "instagram");
      continue;
    }
    if (host === "bsky.app") {
      bluesky = bluesky || extractSocialHandle(urlStr, "bluesky");
      continue;
    }
    if (host.endsWith("tiktok.com")) {
      tiktok = tiktok || extractSocialHandle(urlStr, "tiktok");
      continue;
    }
    if (host.endsWith("youtube.com") || host === "youtu.be") {
      youtube = youtube || urlStr.split("?")[0];
      continue;
    }
    if (!EXCLUDED_WEBSITE_HOSTS.has(host) && !host.endsWith(".mo.gov")) {
      websiteUrl = websiteUrl || urlStr;
    }
  }

  return {
    legislatureUrl,
    ballotpediaUrl,
    linkedin,
    twitter,
    facebook,
    instagram,
    bluesky,
    tiktok,
    youtube,
    websiteUrl,
  };
}

function normName(s: string | null | undefined): string {
  return (s || "")
    .toLowerCase()
    .replace(/[^a-z\s]/g, "")
    .replace(/\s+/g, " ")
    .trim();
}

function samePerson(existing: any, incoming: { openstatesPersonId?: string | null; name: string; firstName: string; lastName: string }): boolean {
  if (existing.openstates_person_id && incoming.openstatesPersonId) {
    return existing.openstates_person_id === incoming.openstatesPersonId;
  }
  const exName = normName(existing.name);
  const inName = normName(incoming.name);
  if (exName && inName && exName === inName) return true;

  const exLast = normName(existing.last_name);
  const inLast = normName(incoming.lastName);
  if (!exLast || !inLast || exLast !== inLast) return false;

  const exFirst = normName(existing.first_name).split(" ")[0] || "";
  const inFirst = normName(incoming.firstName).split(" ")[0] || "";
  if (!exFirst || !inFirst) return true;
  return exFirst === inFirst || exFirst.startsWith(inFirst) || inFirst.startsWith(exFirst);
}

async function downloadAndStorePhoto(photoUrl: string, legislatorId: string): Promise<string | null> {
  if (!photoUrl) return null;
  try {
    const response = await fetch(photoUrl, {
      headers: {
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36",
      },
      signal: AbortSignal.timeout(15000),
    });

    if (!response.ok) {
      console.log(`Photo not found (${response.status}): ${photoUrl}`);
      return null;
    }

    const { contentType, ext } = cleanContentType(response.headers.get("content-type"));
    const arrayBuffer = await response.arrayBuffer();
    if (arrayBuffer.byteLength < 1000) {
      console.log(`Photo too small (${arrayBuffer.byteLength} bytes): ${photoUrl}`);
      return null;
    }

    const storagePath = `${legislatorId}.${ext}`;
    const { error } = await supabase.storage
      .from("legislator-photos")
      .upload(storagePath, arrayBuffer, {
        contentType,
        upsert: true,
      });

    if (error) {
      console.error(`Failed to upload photo ${storagePath}:`, error.message);
      return null;
    }
    return storagePath;
  } catch (err: any) {
    console.error(`Failed to download photo from ${photoUrl}:`, err?.message || String(err));
    return null;
  }
}

interface ParsedLegislator {
  chamber: "upper" | "lower";
  district: string;
  name: string;
  firstName: string;
  lastName: string;
  party: string | null;
  title: string;
  sourcePhotoUrl: string | null;
  capitolPhone: string | null;
  capitolEmail: string | null;
  capitolAddress: string | null;
  districtPhone: string | null;
  districtAddress: string | null;
  websiteUrl: string | null;
  legislatureUrl: string | null;
  ballotpediaUrl: string | null;
  linkedin: string | null;
  twitter: string | null;
  facebook: string | null;
  instagram: string | null;
  bluesky: string | null;
  tiktok: string | null;
  youtube: string | null;
  openstatesPersonId: string;
  divisionId: string;
  extras: Record<string, any>;
}

function processLegislator(person: any): ParsedLegislator | null {
  const role = person.current_role;
  if (!role) return null;
  const chamber: "upper" | "lower" = role.org_classification === "upper" ? "upper" : "lower";
  const district = normalizeDistrict(role.district);
  if (!district) return null;

  let capitolPhone: string | null = null;
  let capitolEmail: string | null = null;
  let capitolAddress: string | null = null;
  let districtPhone: string | null = null;
  let districtAddress: string | null = null;

  for (const office of person.offices || []) {
    const cls = (office.classification || "").toLowerCase();
    const isCapitol =
      cls === "capitol" ||
      (!cls &&
        (office.name?.toLowerCase().includes("capitol") ||
          office.address?.toLowerCase().includes("capitol") ||
          office.address?.toLowerCase().includes("jefferson city")));
    const isDistrict = cls === "district" || (!cls && !isCapitol);

    if (isCapitol) {
      capitolPhone = office.voice || capitolPhone;
      capitolEmail = office.email || capitolEmail;
      capitolAddress = office.address || capitolAddress;
    } else if (isDistrict) {
      districtPhone = office.voice || districtPhone;
      districtAddress = office.address || districtAddress;
    }
  }

  if (!capitolEmail && person.email) {
    capitolEmail = person.email.trim();
  }

  const urls = classifyUrls(chamber, person.links || [], person.sources || []);
  const name = (person.name || "").trim();
  const nameParts = name.split(/\s+/).filter(Boolean);
  const firstName = (person.given_name || nameParts[0] || "").trim();
  const lastName = (person.family_name || nameParts[nameParts.length - 1] || "").trim();

  const extras: Record<string, any> = {};
  if (person.extras?.hometown) extras.hometown = String(person.extras.hometown).trim();

  return {
    chamber,
    district,
    name,
    firstName,
    lastName,
    party: normalizeParty(person.party),
    title: chamber === "lower" ? "Representative" : "Senator",
    sourcePhotoUrl: rewritePhotoUrl(person.image),
    capitolPhone: capitolPhone?.trim() || null,
    capitolEmail: capitolEmail?.trim() || null,
    capitolAddress: capitolAddress?.trim() || null,
    districtPhone: districtPhone?.trim() || null,
    districtAddress: districtAddress?.trim() || null,
    websiteUrl: urls.websiteUrl,
    legislatureUrl: urls.legislatureUrl,
    ballotpediaUrl: urls.ballotpediaUrl,
    linkedin: urls.linkedin,
    twitter: urls.twitter,
    facebook: urls.facebook,
    instagram: urls.instagram,
    bluesky: urls.bluesky,
    tiktok: urls.tiktok,
    youtube: urls.youtube,
    openstatesPersonId: person.id,
    divisionId:
      role.division_id ||
      `ocd-division/country:us/state:mo/${chamber === "upper" ? "sldu" : "sldl"}:${district}`,
    extras,
  };
}

// ============================================================
// NON-DESTRUCTIVE LOOKUP-THEN-UPDATE-OR-INSERT (M1 PARTIAL INDEX SAFE)
// ============================================================

async function upsertLegislatorSafe(
  incoming: ParsedLegislator,
  opts: {
    dryRun: boolean;
    downloadPhotos: boolean;
    forceRefreshPhotos: boolean;
    allowTurnover: boolean;
  }
): Promise<{
  action: "created" | "updated" | "retired_and_inserted" | "skipped_seat_mismatch" | "would_create" | "would_update" | "would_retire_and_insert";
  photoSaved: boolean;
  id?: string;
}> {
  // Step 1: lookup by openstates_person_id
  let existing: any = null;
  if (incoming.openstatesPersonId) {
    const { data } = await supabase
      .from("legislation_legislators")
      .select("*")
      .eq("openstates_person_id", incoming.openstatesPersonId)
      .maybeSingle();
    existing = data;
  }

  // Step 2: lookup current seat occupant by (chamber, district, is_current = true)
  const { data: currentSeat } = await supabase
    .from("legislation_legislators")
    .select("*")
    .eq("chamber", incoming.chamber)
    .eq("district", incoming.district)
    .eq("is_current", true)
    .maybeSingle();

  if (!existing && currentSeat) {
    if (samePerson(currentSeat, incoming)) {
      existing = currentSeat;
    } else {
      if (!opts.allowTurnover) {
        return { action: "skipped_seat_mismatch", photoSaved: false, id: currentSeat.id };
      }
      if (opts.dryRun) {
        return { action: "would_retire_and_insert", photoSaved: false, id: currentSeat.id };
      }
      // Retire outgoing occupant before inserting incoming legislator
      const { error: retireErr } = await supabase
        .from("legislation_legislators")
        .update({ is_current: false, updated_at: new Date().toISOString() })
        .eq("id", currentSeat.id);
      if (retireErr) throw retireErr;

      const newId = crypto.randomUUID();
      let storagePath: string | null = null;
      if (opts.downloadPhotos && incoming.sourcePhotoUrl) {
        storagePath = await downloadAndStorePhoto(incoming.sourcePhotoUrl, newId);
      }

      const { error: insErr } = await supabase.from("legislation_legislators").insert({
        id: newId,
        chamber: incoming.chamber,
        district: incoming.district,
        name: incoming.name,
        first_name: incoming.firstName,
        last_name: incoming.lastName,
        party: incoming.party,
        title: incoming.title,
        photo_storage_path: storagePath,
        photo_url: storagePath ? buildPublicPhotoUrl(storagePath) : null,
        capitol_phone: incoming.capitolPhone,
        capitol_email: incoming.capitolEmail,
        capitol_address: incoming.capitolAddress,
        district_phone: incoming.districtPhone,
        district_address: incoming.districtAddress,
        website_url: incoming.websiteUrl,
        legislature_url: incoming.legislatureUrl,
        ballotpedia_url: incoming.ballotpediaUrl,
        linkedin: incoming.linkedin,
        twitter: incoming.twitter,
        facebook: incoming.facebook,
        instagram: incoming.instagram,
        bluesky: incoming.bluesky,
        tiktok: incoming.tiktok,
        youtube: incoming.youtube,
        openstates_person_id: incoming.openstatesPersonId,
        division_id: incoming.divisionId,
        extras: incoming.extras,
        last_scraped_at: new Date().toISOString(),
        is_current: true,
      });
      if (insErr) throw insErr;
      return { action: "retired_and_inserted", photoSaved: Boolean(storagePath), id: newId };
    }
  }

  // Case A: Update existing matched legislator non-destructively
  if (existing) {
    // If matched by openstates_person_id and seat is currently held by someone else, guard turnover
    if (currentSeat && currentSeat.id !== existing.id) {
      if (!opts.allowTurnover) {
        return { action: "skipped_seat_mismatch", photoSaved: false, id: existing.id };
      }
      if (!opts.dryRun) {
        await supabase
          .from("legislation_legislators")
          .update({ is_current: false, updated_at: new Date().toISOString() })
          .eq("id", currentSeat.id);
      }
    }

    if (opts.dryRun) {
      return { action: "would_update", photoSaved: false, id: existing.id };
    }

    const patch: Record<string, any> = {
      last_scraped_at: new Date().toISOString(),
      updated_at: new Date().toISOString(),
    };

    if (incoming.openstatesPersonId && !existing.openstates_person_id) {
      patch.openstates_person_id = incoming.openstatesPersonId;
    }
    if (incoming.divisionId && !existing.division_id) patch.division_id = incoming.divisionId;
    if (incoming.party && (!existing.party || existing.party === "Democrat")) patch.party = incoming.party;
    if (incoming.capitolEmail && !existing.capitol_email) patch.capitol_email = incoming.capitolEmail;
    if (incoming.capitolPhone && !existing.capitol_phone) patch.capitol_phone = incoming.capitolPhone;
    if (incoming.capitolAddress && !existing.capitol_address) patch.capitol_address = incoming.capitolAddress;
    if (incoming.districtPhone && !existing.district_phone) patch.district_phone = incoming.districtPhone;
    if (incoming.districtAddress && !existing.district_address) patch.district_address = incoming.districtAddress;
    if (incoming.legislatureUrl && !existing.legislature_url) patch.legislature_url = incoming.legislatureUrl;
    if (incoming.websiteUrl && !existing.website_url) patch.website_url = incoming.websiteUrl;
    if (incoming.ballotpediaUrl && !existing.ballotpedia_url) patch.ballotpedia_url = incoming.ballotpediaUrl;
    if (incoming.linkedin && !existing.linkedin) patch.linkedin = incoming.linkedin;
    if (incoming.twitter && !existing.twitter) patch.twitter = incoming.twitter;
    if (incoming.facebook && !existing.facebook) patch.facebook = incoming.facebook;
    if (incoming.instagram && !existing.instagram) patch.instagram = incoming.instagram;
    if (incoming.bluesky && !existing.bluesky) patch.bluesky = incoming.bluesky;
    if (incoming.tiktok && !existing.tiktok) patch.tiktok = incoming.tiktok;
    if (incoming.youtube && !existing.youtube) patch.youtube = incoming.youtube;

    if (Object.keys(incoming.extras).length > 0) {
      patch.extras = { ...(existing.extras || {}), ...incoming.extras };
    }

    let photoSaved = false;
    if (opts.downloadPhotos && incoming.sourcePhotoUrl && (!existing.photo_storage_path || opts.forceRefreshPhotos)) {
      const storagePath = await downloadAndStorePhoto(incoming.sourcePhotoUrl, existing.id);
      if (storagePath) {
        patch.photo_storage_path = storagePath;
        patch.photo_url = buildPublicPhotoUrl(storagePath);
        photoSaved = true;
      }
    } else if (existing.photo_storage_path && !existing.photo_url) {
      patch.photo_url = buildPublicPhotoUrl(existing.photo_storage_path);
    }

    const { error: updErr } = await supabase
      .from("legislation_legislators")
      .update(patch)
      .eq("id", existing.id);
    if (updErr) throw updErr;

    return { action: "updated", photoSaved, id: existing.id };
  }

  // Case C: Brand-new legislator row
  if (opts.dryRun) {
    return { action: "would_create", photoSaved: false };
  }

  const newId = crypto.randomUUID();
  let storagePath: string | null = null;
  if (opts.downloadPhotos && incoming.sourcePhotoUrl) {
    storagePath = await downloadAndStorePhoto(incoming.sourcePhotoUrl, newId);
  }

  const { error: insErr } = await supabase.from("legislation_legislators").insert({
    id: newId,
    chamber: incoming.chamber,
    district: incoming.district,
    name: incoming.name,
    first_name: incoming.firstName,
    last_name: incoming.lastName,
    party: incoming.party,
    title: incoming.title,
    photo_storage_path: storagePath,
    photo_url: storagePath ? buildPublicPhotoUrl(storagePath) : null,
    capitol_phone: incoming.capitolPhone,
    capitol_email: incoming.capitolEmail,
    capitol_address: incoming.capitolAddress,
    district_phone: incoming.districtPhone,
    district_address: incoming.districtAddress,
    website_url: incoming.websiteUrl,
    legislature_url: incoming.legislatureUrl,
    ballotpedia_url: incoming.ballotpediaUrl,
    linkedin: incoming.linkedin,
    twitter: incoming.twitter,
    facebook: incoming.facebook,
    instagram: incoming.instagram,
    bluesky: incoming.bluesky,
    tiktok: incoming.tiktok,
    youtube: incoming.youtube,
    openstates_person_id: incoming.openstatesPersonId,
    division_id: incoming.divisionId,
    extras: incoming.extras,
    last_scraped_at: new Date().toISOString(),
    is_current: true,
  });
  if (insErr) throw insErr;

  return { action: "created", photoSaved: Boolean(storagePath), id: newId };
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

    const chamberParam = String(params.chamber || "both").toLowerCase();
    const dryRun = params.dry_run === true;
    const downloadPhotos = !dryRun && params.download_photos !== false;
    const forceRefreshPhotos = params.force_refresh_photos === true;
    // Default false: OpenStates lags behind MO House XML until Jan 6 swearing-in
    const allowTurnover = params.allow_turnover === true;
    const maxPages = Math.max(1, Number(params.max_pages ?? 5));

    const chambersToProcess: ("lower" | "upper")[] =
      chamberParam === "both" || chamberParam === "all"
        ? ["lower", "upper"]
        : chamberParam === "upper"
        ? ["upper"]
        : ["lower"];

    let totalApiCalls = 0;
    const makeStats = () => ({
      fetched: 0,
      created: 0,
      updated: 0,
      retired_and_inserted: 0,
      skipped_seat_mismatch: 0,
      would_create: 0,
      would_update: 0,
      would_retire_and_insert: 0,
      photos_saved: 0,
      samples: [] as any[],
      errors: [] as any[],
    });

    const results = {
      house: makeStats(),
      senate: makeStats(),
    };

    for (const currentChamber of chambersToProcess) {
      const key = currentChamber === "lower" ? "house" : "senate";
      let page = 1;
      let hasMore = true;

      while (hasMore && page <= maxPages) {
        try {
          const { results: legislators, hasMore: more, apiCalls } = await fetchOpenStatesPeople(currentChamber, page);
          totalApiCalls += apiCalls;
          hasMore = more;

          for (const person of legislators) {
            results[key].fetched++;
            try {
              const parsed = processLegislator(person);
              if (!parsed) continue;

              const outcome = await upsertLegislatorSafe(parsed, {
                dryRun,
                downloadPhotos,
                forceRefreshPhotos,
                allowTurnover,
              });

              if (outcome.action === "created") results[key].created++;
              else if (outcome.action === "updated") results[key].updated++;
              else if (outcome.action === "retired_and_inserted") results[key].retired_and_inserted++;
              else if (outcome.action === "skipped_seat_mismatch") results[key].skipped_seat_mismatch++;
              else if (outcome.action === "would_create") results[key].would_create++;
              else if (outcome.action === "would_update") results[key].would_update++;
              else if (outcome.action === "would_retire_and_insert") results[key].would_retire_and_insert++;

              if (outcome.photoSaved) results[key].photos_saved++;

              if (results[key].samples.length < 3) {
                results[key].samples.push({
                  name: parsed.name,
                  district: parsed.district,
                  party: parsed.party,
                  capitol_email: parsed.capitolEmail,
                  legislature_url: parsed.legislatureUrl,
                  ballotpedia_url: parsed.ballotpediaUrl,
                  linkedin: parsed.linkedin,
                  website_url: parsed.websiteUrl,
                  source_photo_url: parsed.sourcePhotoUrl,
                  planned_action: outcome.action,
                });
              }
            } catch (err: any) {
              results[key].errors.push({ name: person.name, error: err?.message || String(err) });
            }
          }

          page++;
          if (hasMore && page <= maxPages) {
            await new Promise((r) => setTimeout(r, 800));
          }
        } catch (err: any) {
          results[key].errors.push({ page, error: err?.message || String(err) });
          break;
        }
      }
    }

    const duration = Date.now() - startTime;
    return new Response(
      JSON.stringify({
        success: true,
        dry_run: dryRun,
        api_calls_made: totalApiCalls,
        results,
        duration_ms: duration,
      }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  } catch (err: any) {
    console.error("Fatal error:", err);
    return new Response(
      JSON.stringify({ success: false, error: err?.message || String(err) }),
      { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  }
});