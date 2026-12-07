// supabase/functions/scrape-mo-legislators/index.ts
// Scrapes official Missouri General Assembly legislator data:
//   - House: no-WAF XML feed https://documents.house.mo.gov/xml/${yy}${sessionCode}-MemberList.xml & ${yy}${sessionCode}-{001..163}.xml
//   - Senate: redesigned https://www.senate.mo.gov/Senators/ & https://www.senate.mo.gov/Senators/Member?id={id}
// Non-destructive upsert compatible with M1's partial unique index (chamber, district) WHERE is_current = true.
// Supports { dry_run: true } for safe zero-mutation verification.

import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { DOMParser } from "https://deno.land/x/deno_dom@v0.1.38/deno-dom-wasm.ts";

const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
const supabaseServiceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const supabase = createClient(supabaseUrl, supabaseServiceRoleKey);

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-cron-secret",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const browserHeaders = {
  "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36",
  "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
  "Accept-Language": "en-US,en;q=0.9",
};

// ============================================================
// NETWORK, NORMALIZATION & PARSING HELPERS
// ============================================================

async function fetchWithRetry(
  url: string,
  init: RequestInit = {},
  retries = 3,
  timeoutMs = 15000
): Promise<Response> {
  let lastErr: unknown = null;
  for (let attempt = 1; attempt <= retries; attempt++) {
    try {
      const resp = await fetch(url, {
        ...init,
        headers: { ...browserHeaders, ...(init.headers || {}) },
        signal: AbortSignal.timeout(timeoutMs),
      });
      if (resp.status >= 500 || resp.status === 429) {
        await resp.text().catch(() => "");
        lastErr = new Error(`HTTP ${resp.status} for ${url}`);
        if (attempt < retries) {
          await new Promise((r) => setTimeout(r, 500 * attempt));
          continue;
        }
        return resp;
      }
      return resp;
    } catch (err) {
      lastErr = err;
      if (attempt < retries) {
        await new Promise((r) => setTimeout(r, 500 * attempt));
        continue;
      }
    }
  }
  throw lastErr instanceof Error ? lastErr : new Error(String(lastErr));
}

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

function deriveSessionTerm(year: number): string {
  const ga = Math.floor((year - 1821) / 2) + 1;
  const mod100 = ga % 100;
  let suffix = "th";
  if (mod100 < 11 || mod100 > 13) {
    if (ga % 10 === 1) suffix = "st";
    else if (ga % 10 === 2) suffix = "nd";
    else if (ga % 10 === 3) suffix = "rd";
  }
  return `${ga}${suffix}`;
}

function isPlaceholderBio(bio: string | null | undefined): boolean {
  if (!bio) return true;
  const trimmed = bio.trim();
  if (trimmed.length < 50) return true;
  return /^(no biography|tbd|n\/a|coming soon|lorem ipsum)/i.test(trimmed);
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

function decodeEntities(raw: string): string {
  return raw
    .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, "$1")
    .replace(/&nbsp;/gi, " ")
    .replace(/&amp;/gi, "&")
    .replace(/&lt;/gi, "<")
    .replace(/&gt;/gi, ">")
    .replace(/&quot;/gi, '"')
    .replace(/&#39;|&apos;/gi, "'")
    .replace(/&rsquo;|&lsquo;/gi, "'")
    .replace(/&rdquo;|&ldquo;/gi, '"')
    .replace(/&ndash;/gi, "–")
    .replace(/&mdash;/gi, "—")
    .replace(/&#(\d+);/g, (_m, code) => String.fromCharCode(parseInt(code, 10)))
    .replace(/&#x([0-9a-f]+);/gi, (_m, hex) => String.fromCharCode(parseInt(hex, 16)))
    .replace(/\u00a0/g, " ");
}

function xmlTag(xml: string, tagName: string): string | null {
  const re = new RegExp(`<${tagName}\\b[^>]*>([\\s\\S]*?)<\\/${tagName}>`, "i");
  const m = xml.match(re);
  if (!m) return null;
  const cleaned = decodeEntities(m[1]).trim();
  return cleaned || null;
}

function xmlAllTags(xml: string, tagName: string): string[] {
  const re = new RegExp(`<${tagName}\\b[^>]*>([\\s\\S]*?)<\\/${tagName}>`, "gi");
  const out: string[] = [];
  let m: RegExpExecArray | null;
  while ((m = re.exec(xml)) !== null) {
    const val = decodeEntities(m[1]).trim();
    if (val) out.push(val);
  }
  return out;
}

function normName(s: string | null | undefined): string {
  return (s || "")
    .toLowerCase()
    .replace(/[^a-z\s]/g, "")
    .replace(/\s+/g, " ")
    .trim();
}

function samePerson(existing: any, incoming: { name: string; firstName: string; lastName: string }): boolean {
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

// ============================================================
// DATA MODEL
// ============================================================

interface CommitteeEntry {
  name: string;
  role?: string;
  chamber: "upper" | "lower";
  url?: string;
  session?: string;
}

interface ScrapedLegislator {
  name: string;
  firstName: string;
  lastName: string;
  chamber: "upper" | "lower";
  district: string;
  party: string | null;
  title: string;
  sourcePhotoUrl: string | null;
  capitolAddress: string | null;
  capitolPhone: string | null;
  capitolEmail?: string | null; // undefined on Senate so we never clobber existing emails
  leadershipRole: string | null;
  firstElectedYear: number | null;
  biography: string | null;
  legislatureUrl: string;
  divisionId: string;
  sessionTerm: string;
  committees: CommitteeEntry[];
  extras: Record<string, any>;
}

// ============================================================
// HOUSE SCRAPER (OFFICIAL NO-WAF XML FEED)
// ============================================================

async function fetchHouseMemberList(prefix: string): Promise<Array<{ district: number; url: string }>> {
  const listUrl = `https://documents.house.mo.gov/xml/${prefix}-MemberList.xml`;
  const resp = await fetchWithRetry(listUrl);
  if (!resp.ok) {
    throw new Error(`House MemberList XML failed (HTTP ${resp.status}): ${listUrl}`);
  }
  const xml = await resp.text();
  const entries: Array<{ district: number; url: string }> = [];
  const blockRe = /<RepresentativeXML>([\s\S]*?)<\/RepresentativeXML>/gi;
  let m: RegExpExecArray | null;
  while ((m = blockRe.exec(xml)) !== null) {
    const block = m[1];
    const distRaw = xmlTag(block, "RepresentativeDistrict");
    const linkRaw = xmlTag(block, "RepresentativeXMLLink");
    const distNum = distRaw ? parseInt(distRaw, 10) : NaN;
    if (!Number.isNaN(distNum) && linkRaw) {
      entries.push({ district: distNum, url: linkRaw });
    }
  }
  entries.sort((a, b) => a.district - b.district);
  return entries;
}

async function scrapeHouseXml(
  xmlUrl: string,
  year: number,
  fallbackDistrict: number
): Promise<ScrapedLegislator | null> {
  const resp = await fetchWithRetry(xmlUrl);
  if (!resp.ok) return null;
  const xml = await resp.text();

  const firstName = xmlTag(xml, "FirstName") || "";
  const lastName = xmlTag(xml, "LastName") || "";
  const fullName = `${firstName} ${lastName}`.trim();
  if (!fullName || /vacant/i.test(fullName)) return null;

  const districtRaw = xmlTag(xml, "DistrictNum") || String(fallbackDistrict);
  const district = normalizeDistrict(districtRaw);
  if (!district) return null;
  const districtPadded = district.padStart(3, "0");

  const party = normalizeParty(xmlTag(xml, "Party"));
  const yearElectedRaw = xmlTag(xml, "YearElected");
  const yearElectedNum = yearElectedRaw ? parseInt(yearElectedRaw, 10) : NaN;
  const firstElectedYear =
    !Number.isNaN(yearElectedNum) && yearElectedNum >= 1970 && yearElectedNum <= year
      ? yearElectedNum
      : null;

  const hometown = xmlTag(xml, "Hometown");
  const assistant = xmlTag(xml, "LegislativeAssistant");
  const phone = xmlTag(xml, "PhoneNumber");
  const email = xmlTag(xml, "EmailAddress");
  const photoLink = xmlTag(xml, "PhotoLink");
  const rawBio = xmlTag(xml, "Biography");
  const biography = rawBio && !isPlaceholderBio(rawBio) ? rawBio.replace(/[ \t]+/g, " ").trim() : null;

  let rawAddress = xmlTag(xml, "CapitolAddress");
  let room: string | null = null;
  if (rawAddress) {
    const roomMatch = rawAddress.match(/Room\s+([A-Za-z0-9-]+)\b/i);
    if (roomMatch) room = roomMatch[1].trim();
    rawAddress = rawAddress.replace(/,\s*Room\s*,/i, ",").replace(/\s+/g, " ").trim();
  }

  // Deduplicate CountyName preserving order
  const rawCounties = xmlAllTags(xml, "CountyName");
  const seenCounties = new Set<string>();
  const counties: string[] = [];
  for (const c of rawCounties) {
    const key = c.toLowerCase();
    if (!seenCounties.has(key)) {
      seenCounties.add(key);
      counties.push(c);
    }
  }

  const extras: Record<string, any> = {};
  if (hometown) extras.hometown = hometown;
  if (room) extras.room = room;
  if (counties.length > 0) extras.counties = counties;
  if (assistant) extras.legislative_assistant = assistant;

  return {
    name: fullName,
    firstName,
    lastName,
    chamber: "lower",
    district,
    party,
    title: "Representative",
    sourcePhotoUrl: photoLink,
    capitolAddress:
      rawAddress || "MO House of Representatives, 201 West Capitol Avenue, Jefferson City MO 65101",
    capitolPhone: phone,
    capitolEmail: email,
    leadershipRole: null,
    firstElectedYear,
    biography,
    legislatureUrl: `https://house.mo.gov/MemberDetails.aspx?year=${year}&code=R&district=${districtPadded}`,
    divisionId: `ocd-division/country:us/state:mo/sldl:${district}`,
    sessionTerm: deriveSessionTerm(year),
    committees: [],
    extras,
  };
}

// ============================================================
// SENATE SCRAPER (REDESIGNED senate.mo.gov/Senators/ & Member?id=*)
// ============================================================

interface SenateCardInfo {
  memberId: string;
  fullName: string;
  district: number;
  portraitUrl: string | null;
  memberUrl: string;
}

async function fetchSenateDirectory(year: number): Promise<{
  senators: SenateCardInfo[];
  skippedVacant: number;
  sessionTerm: string;
}> {
  const dirUrl = "https://www.senate.mo.gov/Senators/";
  const resp = await fetchWithRetry(dirUrl);
  if (!resp.ok) {
    throw new Error(`Senate directory failed (HTTP ${resp.status}): ${dirUrl}`);
  }
  const html = await resp.text();
  const doc = new DOMParser().parseFromString(html, "text/html");
  if (!doc) throw new Error("Failed to parse Senate directory HTML");

  // Detect GA header directly from page so we don't mis-stamp 104th onto 103rd before Jan 6
  let sessionTerm = deriveSessionTerm(year);
  if (/One Hundred Fourth General Assembly/i.test(html)) sessionTerm = "104th";
  else if (/One Hundred Third General Assembly/i.test(html)) sessionTerm = "103rd";

  const anchors = doc.querySelectorAll(".senators-grid a, a[href*='Senators/Member?id='], a[href*='VacantSenator']");
  const seenIds = new Set<string>();
  const senators: SenateCardInfo[] = [];
  let skippedVacant = 0;

  for (const el of anchors) {
    const a = el as any;
    const href: string = a.getAttribute("href") || "";
    const ariaLabel: string = a.getAttribute("aria-label") || "";
    const footerText: string = (a.querySelector(".card__footer")?.textContent || a.textContent || "").trim();

    if (/VacantSenator/i.test(href) || /\bVacant\b/i.test(ariaLabel) || /\bVacant\b/i.test(footerText)) {
      if (!seenIds.has(href)) {
        seenIds.add(href);
        skippedVacant++;
      }
      continue;
    }

    const idMatch = href.match(/Member\?id=(\d+)/i);
    if (!idMatch) continue;
    const memberId = idMatch[1];
    if (seenIds.has(memberId)) continue;
    seenIds.add(memberId);

    const distMatch = footerText.match(/District\s+(\d+)/i);
    if (!distMatch) continue;
    const district = parseInt(distMatch[1], 10);

    let fullName = "";
    const ariaMatch = ariaLabel.match(/View\s+Senator\s+(.+?)\s+details\s+page/i);
    if (ariaMatch) {
      fullName = ariaMatch[1].trim();
    }
    if (!fullName) {
      const imgAlt = a.querySelector("img")?.getAttribute("alt") || "";
      fullName = imgAlt.replace(/^Senator\s+/i, "").trim();
    }
    if (!fullName) {
      fullName = footerText
        .replace(/District\s+\d+/i, "")
        .replace(/^Senator\s+/i, "")
        .trim();
    }
    if (!fullName) continue;

    const imgSrc: string | null = a.querySelector("img")?.getAttribute("src") || null;
    const memberUrl = href.startsWith("http")
      ? href
      : `https://www.senate.mo.gov/Senators/Member?id=${memberId}`;

    senators.push({
      memberId,
      fullName,
      district,
      portraitUrl: imgSrc
        ? imgSrc.startsWith("http")
          ? imgSrc
          : `https://www.senate.mo.gov${imgSrc.startsWith("/") ? "" : "/"}${imgSrc}`
        : null,
      memberUrl,
    });
  }

  senators.sort((a, b) => a.district - b.district);
  return { senators, skippedVacant, sessionTerm };
}

function cleanSenateBioParagraph(innerHtml: string): string {
  const withNewlines = innerHtml.replace(/<br\s*\/?>/gi, "\n").replace(/<[^>]+>/g, " ");
  return decodeEntities(withNewlines)
    .split("\n")
    .map((line) => line.replace(/[ \t]+/g, " ").trim())
    .filter((line) => line.length > 0)
    .join("\n\n");
}

async function scrapeSenateMember(
  card: SenateCardInfo,
  sessionTerm: string,
  year: number
): Promise<ScrapedLegislator | null> {
  const resp = await fetchWithRetry(card.memberUrl);
  if (!resp.ok) return null;
  const html = await resp.text();
  const doc = new DOMParser().parseFromString(html, "text/html");
  if (!doc) return null;

  const nameParts = card.fullName.split(/\s+/).filter(Boolean);
  const firstName = nameParts[0] || "";
  const lastName = nameParts[nameParts.length - 1] || "";
  const district = String(card.district);

  // 1. Contact info card (address, room, phone, legislative staff)
  let capitolAddress: string | null = null;
  let room: string | null = null;
  let capitolPhone: string | null = null;
  let staffList: string[] = [];

  const bodyText = doc.body?.textContent || "";
  const addrMatch = html.match(/(201\s+W\.?\s*Capitol\s+Ave[^<]*(?:<br\s*\/?>\s*[^<]+){0,3})/i);
  if (addrMatch) {
    const lines = decodeEntities(addrMatch[1].replace(/<br\s*\/?>/gi, "\n").replace(/<[^>]+>/g, ""))
      .split("\n")
      .map((l) => l.replace(/\s+/g, " ").trim())
      .filter(Boolean);
    const addrLines: string[] = [];
    for (const line of lines) {
      const pMatch = line.match(/(\d{3}-\d{3}-\d{4})/);
      if (pMatch) {
        capitolPhone = capitolPhone || pMatch[1];
      } else {
        addrLines.push(line);
      }
      const rMatch = line.match(/Rm\.?\s*([A-Za-z0-9-]+)/i);
      if (rMatch) room = room || rMatch[1];
    }
    if (addrLines.length > 0) capitolAddress = addrLines.join(", ");
  }

  if (!capitolPhone) {
    const pMatch = bodyText.match(/(573-\d{3}-\d{4})/);
    if (pMatch) capitolPhone = pMatch[1];
  }

  // 2. Detail-grid label/value pairs (Party, Leadership, First Elected, Legislative Staff)
  let party: string | null = null;
  let leadershipRole: string | null = null;
  let firstElectedYear: number | null = null;

  const gridItems = doc.querySelectorAll(".detail-grid__item");
  for (const item of gridItems) {
    const el = item as any;
    const label = (el.querySelector(".detail-grid__label, .heading--label, dt, strong")?.textContent || "").trim().toLowerCase();
    const valEl = el.querySelector(".detail-grid__value, dd");
    const valHtml = valEl ? valEl.innerHTML : el.innerHTML;
    const valText = decodeEntities((valEl?.textContent || el.textContent || "").replace(/\s+/g, " ").trim());

    if (label.includes("party")) {
      const cleaned = valText.replace(/^party\s*:?\s*/i, "").trim();
      if (cleaned.includes(" - ")) {
        const idx = cleaned.lastIndexOf(" - ");
        const left = cleaned.slice(0, idx).trim();
        const right = cleaned.slice(idx + 3).trim();
        if (left) leadershipRole = left;
        party = normalizeParty(right);
      } else {
        party = normalizeParty(cleaned);
      }
    } else if (label.includes("first elected")) {
      const ym = valText.match(/\b(19\d{2}|20\d{2})\b/);
      if (ym) {
        const y = parseInt(ym[1], 10);
        if (y >= 1970 && y <= year) firstElectedYear = y;
      }
    } else if (label.includes("legislative staff") || label.includes("staff")) {
      const staffRaw = decodeEntities(valHtml.replace(/<br\s*\/?>/gi, "\n").replace(/<[^>]+>/g, ""))
        .split("\n")
        .map((s) => s.replace(/\s+/g, " ").trim())
        .filter((s) => s.length > 0 && !/^legislative staff$/i.test(s));
      if (staffRaw.length > 0) staffList = staffRaw;
    }
  }

  // 3. Counties
  const countiesText = decodeEntities(
    (doc.querySelector("details.notes-section .notes-content")?.textContent || "").replace(/\s+/g, " ").trim()
  );

  // 4. Portrait URL (prefer exact SenatorPortraits image on page)
  let portraitUrl = card.portraitUrl;
  const pagePortrait = doc.querySelector("img[src*='SenatorPortraits']")?.getAttribute("src");
  if (pagePortrait) {
    portraitUrl = pagePortrait.startsWith("http")
      ? pagePortrait
      : `https://www.senate.mo.gov${pagePortrait.startsWith("/") ? "" : "/"}${pagePortrait}`;
  }

  // 5. Biography (<br>-safe, stops before Statewide Committees / Legislative Review / widgets)
  const stopBioRe =
    /^(Statewide Committees|Prior Legislative Service|Legislative Committees|Committee Assignments|End of Session|Senator .+ Legislative Review)/i;
  const bioParts: string[] = [];
  const bioCardBody = doc.querySelector(".bio-mobile-last .card__body");
  const bioParagraphNodes = bioCardBody ? bioCardBody.querySelectorAll("p") : doc.querySelectorAll(".card__body p");

  for (const pNode of bioParagraphNodes) {
    const pEl = pNode as any;
    const inner = pEl.innerHTML || "";
    if (/<table\b/i.test(inner)) break;
    const plain = cleanSenateBioParagraph(inner);
    if (!plain) continue;
    if (stopBioRe.test(plain)) break;
    if (plain.length < 30 && (/<img\b/i.test(inner) || /<a\b/i.test(inner))) continue;
    if (plain.length >= 40 || bioParts.length > 0) {
      bioParts.push(plain);
    }
  }
  const joinedBio = bioParts.join("\n\n").trim();
  const biography = !isPlaceholderBio(joinedBio) ? joinedBio : null;

  // 6. Committees (structured M1 jsonb array)
  const committees: CommitteeEntry[] = [];
  const seenComm = new Set<string>();
  const roleSuffixRe = /,\s*(Chair|Vice-Chair|Vice Chair|Ranking Minority Member|Secretary|Co-Chair)$/i;

  for (const linkNode of doc.querySelectorAll("a[href*='CommitteeDetail']")) {
    const a = linkNode as any;
    const href: string = a.getAttribute("href") || "";
    const rawText = decodeEntities((a.textContent || "").replace(/\s+/g, " ").trim());
    if (!rawText) continue;

    let name = rawText;
    let role: string | undefined;
    const roleMatch = rawText.match(roleSuffixRe);
    if (roleMatch) {
      role = roleMatch[1].trim();
      name = rawText.slice(0, roleMatch.index).trim();
    }

    const fullUrl = href.startsWith("http")
      ? href
      : `https://www.senate.mo.gov${href.startsWith("/") ? "" : "/"}${href}`;
    const yearMatch = fullUrl.match(/[?&]year=(\d{4})/i);
    const key = `${name.toLowerCase()}|${role || ""}`;
    if (seenComm.has(key)) continue;
    seenComm.add(key);

    const entry: CommitteeEntry = { name, chamber: "upper", url: fullUrl };
    if (role) entry.role = role;
    if (yearMatch) entry.session = yearMatch[1];
    committees.push(entry);
  }

  const extras: Record<string, any> = {};
  if (room) extras.room = room;
  if (countiesText) extras.counties = countiesText;
  if (staffList.length > 0) extras.legislative_assistant = staffList.join("; ");

  return {
    name: card.fullName,
    firstName,
    lastName,
    chamber: "upper",
    district,
    party,
    title: "Senator",
    sourcePhotoUrl: portraitUrl,
    capitolAddress: capitolAddress || "Missouri State Capitol, 201 W Capitol Ave, Jefferson City, MO 65101",
    capitolPhone,
    // Intentionally omit capitolEmail so we never clobber existing @senate.mo.gov addresses
    leadershipRole,
    firstElectedYear,
    biography,
    legislatureUrl: card.memberUrl,
    divisionId: `ocd-division/country:us/state:mo/sldu:${district}`,
    sessionTerm,
    committees,
    extras,
  };
}

// ============================================================
// PHOTO STORAGE & NON-DESTRUCTIVE UPSERT
// ============================================================

async function downloadAndStorePhoto(photoUrl: string, legislatorId: string): Promise<string | null> {
  if (!photoUrl) return null;
  try {
    const resp = await fetchWithRetry(photoUrl, {}, 2, 15000);
    if (!resp.ok) return null;

    const { contentType, ext } = cleanContentType(resp.headers.get("content-type"));
    const buf = await resp.arrayBuffer();
    if (buf.byteLength < 1000) return null;

    const storagePath = `${legislatorId}.${ext}`;
    const { error } = await supabase.storage
      .from("legislator-photos")
      .upload(storagePath, buf, {
        contentType,
        upsert: true,
      });
    if (error) {
      console.error(`Failed uploading photo ${storagePath}:`, error.message);
      return null;
    }
    return storagePath;
  } catch (err: any) {
    console.error(`Failed downloading photo ${photoUrl}:`, err?.message || String(err));
    return null;
  }
}

async function upsertLegislatorSafe(
  incoming: ScrapedLegislator,
  opts: {
    dryRun: boolean;
    downloadPhotos: boolean;
    forceRefreshPhotos: boolean;
    allowTurnover: boolean;
  }
): Promise<{
  action:
    | "created"
    | "updated"
    | "retired_and_inserted"
    | "skipped_seat_mismatch"
    | "would_create"
    | "would_update"
    | "would_retire_and_insert";
  photoSaved: boolean;
  id?: string;
}> {
  const { data: currentSeat } = await supabase
    .from("legislation_legislators")
    .select("*")
    .eq("chamber", incoming.chamber)
    .eq("district", incoming.district)
    .eq("is_current", true)
    .maybeSingle();

  // Case A: Same person occupies current seat -> non-destructive sparse update
  if (currentSeat && samePerson(currentSeat, incoming)) {
    if (opts.dryRun) {
      return { action: "would_update", photoSaved: false, id: currentSeat.id };
    }

    const patch: Record<string, any> = {
      name: incoming.name,
      first_name: incoming.firstName,
      last_name: incoming.lastName,
      title: incoming.title,
      legislature_url: incoming.legislatureUrl,
      last_scraped_at: new Date().toISOString(),
      updated_at: new Date().toISOString(),
    };

    if (incoming.party) patch.party = incoming.party;
    if (incoming.capitolPhone) patch.capitol_phone = incoming.capitolPhone;
    if (incoming.capitolAddress && (!currentSeat.capitol_address || incoming.extras.room)) {
      patch.capitol_address = incoming.capitolAddress;
    }
    if (incoming.capitolEmail && !currentSeat.capitol_email) {
      patch.capitol_email = incoming.capitolEmail;
    }
    if (incoming.leadershipRole && !currentSeat.leadership_role) {
      patch.leadership_role = incoming.leadershipRole;
    }
    if (incoming.firstElectedYear && !currentSeat.first_elected_year) {
      patch.first_elected_year = incoming.firstElectedYear;
    }
    if (incoming.divisionId && !currentSeat.division_id) {
      patch.division_id = incoming.divisionId;
    }
    if (incoming.sessionTerm && !currentSeat.session_term) {
      patch.session_term = incoming.sessionTerm;
    }
    if (incoming.biography && isPlaceholderBio(currentSeat.biography)) {
      patch.biography = incoming.biography;
    }
    if (incoming.committees.length > 0) {
      patch.committees = incoming.committees;
    }
    if (Object.keys(incoming.extras).length > 0) {
      patch.extras = { ...(currentSeat.extras || {}), ...incoming.extras };
    }

    let photoSaved = false;
    if (opts.downloadPhotos && incoming.sourcePhotoUrl && (!currentSeat.photo_storage_path || opts.forceRefreshPhotos)) {
      const storagePath = await downloadAndStorePhoto(incoming.sourcePhotoUrl, currentSeat.id);
      if (storagePath) {
        patch.photo_storage_path = storagePath;
        patch.photo_url = buildPublicPhotoUrl(storagePath);
        photoSaved = true;
      }
    } else if (currentSeat.photo_storage_path && !currentSeat.photo_url) {
      patch.photo_url = buildPublicPhotoUrl(currentSeat.photo_storage_path);
    }

    const { error } = await supabase.from("legislation_legislators").update(patch).eq("id", currentSeat.id);
    if (error) throw error;
    return { action: "updated", photoSaved, id: currentSeat.id };
  }

  // Case B: Current seat occupied by a DIFFERENT person (genuine seat turnover)
  if (currentSeat) {
    if (!opts.allowTurnover) {
      return { action: "skipped_seat_mismatch", photoSaved: false, id: currentSeat.id };
    }
    if (opts.dryRun) {
      return { action: "would_retire_and_insert", photoSaved: false, id: currentSeat.id };
    }

    const { error: retireErr } = await supabase
      .from("legislation_legislators")
      .update({ is_current: false, updated_at: new Date().toISOString() })
      .eq("id", currentSeat.id);
    if (retireErr) throw retireErr;
  }

  // Case B (insert step) & Case C (vacant seat insert)
  if (opts.dryRun) {
    return { action: "would_create", photoSaved: false };
  }

  const newId = crypto.randomUUID();
  let storagePath: string | null = null;
  if (opts.downloadPhotos && incoming.sourcePhotoUrl) {
    storagePath = await downloadAndStorePhoto(incoming.sourcePhotoUrl, newId);
  }

  const insertPayload: Record<string, any> = {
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
    capitol_address: incoming.capitolAddress,
    capitol_phone: incoming.capitolPhone,
    leadership_role: incoming.leadershipRole,
    first_elected_year: incoming.firstElectedYear,
    biography: incoming.biography,
    legislature_url: incoming.legislatureUrl,
    division_id: incoming.divisionId,
    session_term: incoming.sessionTerm,
    committees: incoming.committees,
    extras: incoming.extras,
    last_scraped_at: new Date().toISOString(),
    is_current: true,
  };
  if (incoming.capitolEmail !== undefined) {
    insertPayload.capitol_email = incoming.capitolEmail;
  }

  const { error: insErr } = await supabase.from("legislation_legislators").insert(insertPayload);
  if (insErr) throw insErr;

  return {
    action: currentSeat ? "retired_and_inserted" : "created",
    photoSaved: Boolean(storagePath),
    id: newId,
  };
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

    const year = Number(params.year ?? 2027);
    const sessionCode = String(params.session_code ?? "1");
    const housePrefix = `${String(year).slice(-2)}${sessionCode}`; // 2027 -> "271"
    const chamberParam = String(params.chamber || "all").toLowerCase();
    const startDistrict = Math.max(1, Number(params.start_district ?? 1));
    const maxDistrictsParam = params.max_districts !== undefined ? Number(params.max_districts) : null;
    const dryRun = params.dry_run === true;
    const downloadPhotos = !dryRun && params.download_photos !== false;
    const forceRefreshPhotos = params.force_refresh_photos === true;
    const allowTurnover = params.allow_turnover !== false;

    const doHouse = chamberParam === "all" || chamberParam === "both" || chamberParam === "lower";
    const doSenate = chamberParam === "all" || chamberParam === "both" || chamberParam === "upper";

    const makeStats = () => ({
      processed: 0,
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
      senate: { ...makeStats(), skipped_vacant: 0, detected_session_term: null as string | null },
    };

    // 1. HOUSE (documents.house.mo.gov/xml/${housePrefix}-*)
    if (doHouse) {
      const houseLimit = maxDistrictsParam ?? 163;
      const endDistrict = Math.min(startDistrict + houseLimit - 1, 163);
      const memberList = await fetchHouseMemberList(housePrefix);
      const targets = memberList.filter((m) => m.district >= startDistrict && m.district <= endDistrict);

      for (const entry of targets) {
        results.house.processed++;
        try {
          const scraped = await scrapeHouseXml(entry.url, year, entry.district);
          if (!scraped) continue;

          const outcome = await upsertLegislatorSafe(scraped, {
            dryRun,
            downloadPhotos,
            forceRefreshPhotos,
            allowTurnover,
          });

          if (outcome.action === "created") results.house.created++;
          else if (outcome.action === "updated") results.house.updated++;
          else if (outcome.action === "retired_and_inserted") results.house.retired_and_inserted++;
          else if (outcome.action === "skipped_seat_mismatch") results.house.skipped_seat_mismatch++;
          else if (outcome.action === "would_create") results.house.would_create++;
          else if (outcome.action === "would_update") results.house.would_update++;
          else if (outcome.action === "would_retire_and_insert") results.house.would_retire_and_insert++;
          if (outcome.photoSaved) results.house.photos_saved++;

          if (results.house.samples.length < 5) {
            results.house.samples.push({
              name: scraped.name,
              district: scraped.district,
              party: scraped.party,
              capitol_email: scraped.capitolEmail,
              first_elected_year: scraped.firstElectedYear,
              source_photo_url: scraped.sourcePhotoUrl,
              session_term: scraped.sessionTerm,
              extras: scraped.extras,
              planned_action: outcome.action,
            });
          }

          await new Promise((r) => setTimeout(r, 150));
        } catch (err: any) {
          results.house.errors.push({ district: entry.district, error: err?.message || String(err) });
        }
      }
    }

    // 2. SENATE (senate.mo.gov/Senators/ & Member?id=*)
    if (doSenate) {
      const senateLimit = maxDistrictsParam ?? 34;
      const endDistrict = Math.min(startDistrict + senateLimit - 1, 34);
      const { senators, skippedVacant, sessionTerm } = await fetchSenateDirectory(year);
      results.senate.skipped_vacant = skippedVacant;
      results.senate.detected_session_term = sessionTerm;

      const targets = senators.filter((s) => s.district >= startDistrict && s.district <= endDistrict);

      for (const card of targets) {
        results.senate.processed++;
        try {
          const scraped = await scrapeSenateMember(card, sessionTerm, year);
          if (!scraped) continue;

          const outcome = await upsertLegislatorSafe(scraped, {
            dryRun,
            downloadPhotos,
            forceRefreshPhotos,
            allowTurnover,
          });

          if (outcome.action === "created") results.senate.created++;
          else if (outcome.action === "updated") results.senate.updated++;
          else if (outcome.action === "retired_and_inserted") results.senate.retired_and_inserted++;
          else if (outcome.action === "skipped_seat_mismatch") results.senate.skipped_seat_mismatch++;
          else if (outcome.action === "would_create") results.senate.would_create++;
          else if (outcome.action === "would_update") results.senate.would_update++;
          else if (outcome.action === "would_retire_and_insert") results.senate.would_retire_and_insert++;
          if (outcome.photoSaved) results.senate.photos_saved++;

          if (results.senate.samples.length < 5) {
            results.senate.samples.push({
              name: scraped.name,
              district: scraped.district,
              party: scraped.party,
              leadership_role: scraped.leadershipRole,
              first_elected_year: scraped.firstElectedYear,
              legislature_url: scraped.legislatureUrl,
              source_photo_url: scraped.sourcePhotoUrl,
              committees_count: scraped.committees.length,
              biography_length: scraped.biography?.length ?? 0,
              session_term: scraped.sessionTerm,
              planned_action: outcome.action,
            });
          }

          await new Promise((r) => setTimeout(r, 200));
        } catch (err: any) {
          results.senate.errors.push({ district: card.district, error: err?.message || String(err) });
        }
      }
    }

    const duration = Date.now() - startTime;
    return new Response(
      JSON.stringify({
        success: true,
        dry_run: dryRun,
        year,
        house_xml_prefix: housePrefix,
        results,
        duration_ms: duration,
      }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  } catch (err: any) {
    console.error("Scrape failed:", err);
    return new Response(
      JSON.stringify({ success: false, error: err?.message || String(err) }),
      { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  }
});