#!/usr/bin/env python3
"""Fill social media, website, Ballotpedia and missing biographies for current legislators.

Sources, in priority order (first verifiable value wins, NULL columns only):
  1. public.candidates rows linked via legislator_id (state legislative offices,
     most recent election_year first).
  2. openstates/people (shallow sparse checkout of data/mo): `ids` and the
     curated `links`/`sources` URLs (LinkedIn, personal/campaign sites, Ballotpedia).
  3. Ballotpedia profile pages (contact links in the infobox), fetched politely.
     Ballotpedia sits behind an AWS WAF challenge for non-browser clients; when the
     challenge is served this pass is skipped entirely (never bypassed).

Biographies are written only where the column is NULL or <= 80 characters. They are
composed from official roster facts already stored on the row (chamber, district,
party, counties, hometown, first elected year, leadership role, all sourced from
house.mo.gov / senate.mo.gov), followed by the Wikipedia summary when openstates
lists a Wikipedia source for that person.

Nothing is guessed: free-text values such as "Price for MO" or a Bluesky name
without a full handle are rejected, campaign domains must answer HTTP < 400, and
non-personal links (party, legislature, Ballotpedia, UpBallot, employer sites) are
refused. Provenance is merged into extras->'social_sources' and extras->'bio_source'.

Usage:
  python3 enrich_socials_bios.py --dry-run
  python3 enrich_socials_bios.py
"""

from __future__ import annotations

import argparse
import html as html_lib
import json
import re
import subprocess
import time
import urllib.parse
from pathlib import Path
from typing import Any

import yaml

from common import MoydClient, fetch_url
from link_candidates import NICKNAME_GROUPS

OPENSTATES_REPO = "https://github.com/openstates/people.git"
OPENSTATES_DIR = Path("/tmp/openstates-people")
BALLOTPEDIA_UA = "MoYD-legislation-sync/1.0 (+https://moyoungdemocrats.org; andrew@moyoungdemocrats.org)"
WIKI_UA = BALLOTPEDIA_UA

SOCIAL_COLS = (
    "twitter", "facebook", "instagram", "linkedin", "bluesky",
    "tiktok", "youtube", "website_url", "ballotpedia_url",
)

# Hosts that are never a legislator's own website.
NON_PERSONAL_HOSTS = (
    "ballotpedia.org", "upballot.com", "mo.gov", "votesmart.org", "wikipedia.org",
    "facebook.com", "fb.com", "twitter.com", "x.com", "instagram.com", "linkedin.com",
    "tiktok.com", "youtube.com", "bsky.app", "bluesky.com", "linktr.ee", "actblue.com",
    "secure.actblue.com", "winred.com", "google.com", "missouridemocrats.org",
    "mogop.org", "missourigop.org", "congressweb.com",
    # Employer / firm sites listed in openstates links, not campaign or member sites.
    "baileyglasser.com", "mopoliticalconsulting.com", "marlonsandersonlawstl.com",
    "ponderzimmermann.com",
)
PARTY_SLUG_RE = re.compile(
    r"^(mo|missouri)(house|senate)?(gop|dems?|democrats|democraticparty|republicans?|republicanparty)$"
    r"|^(mohouse|mosenate|house|senate)(gop|dems|democrats|republicans)$",
    re.IGNORECASE,
)
TWITTER_RESERVED = {"home", "intent", "share", "search", "hashtag", "i", "login", "signup"}
FACEBOOK_RESERVED = {"sharer", "sharer.php", "share", "dialog", "plugins", "events", "hashtag", "login", "groups"}
INSTAGRAM_RESERVED = {"p", "reel", "explore", "accounts", "stories"}

HOMETOWN_FIXES = {"St. Jospeh": "St. Joseph", "St Joseph": "St. Joseph", "Wayneville": "Waynesville"}


# ---------------------------------------------------------------------------
# Normalizers: return a canonical https URL or None when the value is not a
# verifiable personal link.
# ---------------------------------------------------------------------------

def _first_token(raw: str | None) -> str:
    s = (raw or "").strip()
    if not s or s.lower() in {"n/a", "na", "none", "null", "-"}:
        return ""
    return s


def _as_url(raw: str) -> urllib.parse.ParseResult | None:
    s = raw.strip()
    if " " in s:
        return None
    if not re.match(r"^https?://", s, re.IGNORECASE):
        s = "https://" + s.lstrip("/")
    p = urllib.parse.urlparse(s)
    if not p.netloc or "." not in p.netloc:
        return None
    return p


def _host(p: urllib.parse.ParseResult) -> str:
    h = p.netloc.lower().split("@")[-1].split(":")[0]
    return h[4:] if h.startswith("www.") else h


def _host_is(host: str, domain: str) -> bool:
    return host == domain or host.endswith("." + domain)


def norm_twitter(raw: str | None) -> str | None:
    s = _first_token(raw)
    if not s:
        return None
    m = re.fullmatch(r"@?([A-Za-z0-9_]{1,15})", s)
    handle = m.group(1) if m else None
    if not handle:
        p = _as_url(s)
        if not p or not any(_host_is(_host(p), d) for d in ("twitter.com", "x.com")):
            return None
        seg = [x for x in p.path.split("/") if x]
        if not seg or not re.fullmatch(r"[A-Za-z0-9_]{1,15}", seg[0]):
            return None
        handle = seg[0]
    if handle.lower() in TWITTER_RESERVED:
        return None
    return f"https://x.com/{handle}"


def norm_facebook(raw: str | None) -> str | None:
    s = _first_token(raw)
    p = _as_url(s) if s else None
    if not p or not any(_host_is(_host(p), d) for d in ("facebook.com", "fb.com")):
        return None
    seg = [x for x in p.path.split("/") if x]
    if not seg or seg[0].lower() in FACEBOOK_RESERVED:
        return None
    if seg[0].lower() == "profile.php":
        fid = urllib.parse.parse_qs(p.query).get("id", [""])[0]
        return f"https://www.facebook.com/profile.php?id={fid}" if fid.isdigit() else None
    if seg[0].lower() == "people" and len(seg) >= 3:
        return f"https://www.facebook.com/people/{seg[1]}/{seg[2]}"
    if seg[0].lower() == "pages" and len(seg) >= 3:
        return f"https://www.facebook.com/pages/{seg[1]}/{seg[2]}"
    slug = seg[0]
    if not re.fullmatch(r"[A-Za-z0-9.\-_]{2,80}", slug) or PARTY_SLUG_RE.match(slug):
        return None
    return f"https://www.facebook.com/{slug}"


def norm_instagram(raw: str | None) -> str | None:
    s = _first_token(raw)
    if not s:
        return None
    m = re.fullmatch(r"@?([A-Za-z0-9._]{1,30})", s)
    handle = m.group(1) if m and ("@" in s or "." not in s) else None
    if not handle:
        p = _as_url(s)
        if not p or not _host_is(_host(p), "instagram.com"):
            return None
        seg = [x for x in p.path.split("/") if x]
        if not seg or not re.fullmatch(r"[A-Za-z0-9._]{1,30}", seg[0]):
            return None
        handle = seg[0]
    if handle.lower() in INSTAGRAM_RESERVED:
        return None
    return f"https://www.instagram.com/{handle}"


def norm_linkedin(raw: str | None) -> str | None:
    s = _first_token(raw)
    p = _as_url(s) if s else None
    if not p or not _host_is(_host(p), "linkedin.com"):
        return None
    seg = [x for x in p.path.split("/") if x]
    if len(seg) < 2 or seg[0] != "in" or not re.fullmatch(r"[A-Za-z0-9\-_%]{3,100}", seg[1]):
        return None
    return f"https://www.linkedin.com/in/{seg[1]}"


def norm_bluesky(raw: str | None) -> str | None:
    """Accept only a full Bluesky handle (contains a dot) or a bsky.app profile URL."""
    s = _first_token(raw)
    if not s:
        return None
    m = re.fullmatch(r"@?([A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)+)", s)
    if m and not s.lower().startswith(("http", "bluesky.com", "bsky.app")):
        return f"https://bsky.app/profile/{m.group(1).lower()}"
    p = _as_url(s)
    if not p or not _host_is(_host(p), "bsky.app"):
        return None
    seg = [x for x in p.path.split("/") if x]
    if len(seg) >= 2 and seg[0] == "profile" and "." in seg[1]:
        return f"https://bsky.app/profile/{seg[1].lower()}"
    return None


def norm_tiktok(raw: str | None) -> str | None:
    s = _first_token(raw)
    if not s:
        return None
    s = s.split()[0]
    m = re.fullmatch(r"@([A-Za-z0-9._]{2,24})", s)
    if m:
        return f"https://www.tiktok.com/@{m.group(1)}"
    p = _as_url(s)
    if not p or not _host_is(_host(p), "tiktok.com"):
        return None
    seg = [x for x in p.path.split("/") if x]
    if not seg:
        return None
    handle = seg[0].lstrip("@")
    if not re.fullmatch(r"[A-Za-z0-9._]{2,24}", handle):
        return None
    return f"https://www.tiktok.com/@{handle}"


def norm_youtube(raw: str | None) -> str | None:
    s = _first_token(raw)
    if not s:
        return None
    p = _as_url(s)
    if not p or not _host_is(_host(p), "youtube.com"):
        return None
    seg = [x for x in p.path.split("/") if x]
    if seg and seg[0].startswith("@"):
        return f"https://www.youtube.com/{seg[0]}"
    if len(seg) >= 2 and seg[0] in ("channel", "c", "user"):
        return f"https://www.youtube.com/{seg[0]}/{seg[1]}"
    return None


def norm_ballotpedia(raw: str | None) -> str | None:
    s = _first_token(raw)
    p = _as_url(s) if s else None
    if not p or _host(p) != "ballotpedia.org":
        return None
    seg = [x for x in p.path.split("/") if x]
    if len(seg) != 1 or not re.fullmatch(r"[^?#\s]+_[^?#\s]+", seg[0]):
        return None
    return f"https://ballotpedia.org/{seg[0]}"


_website_cache: dict[str, bool] = {}


def _website_alive(url: str) -> bool:
    if url not in _website_cache:
        ok = False
        try:
            st, _, _ = fetch_url(url, timeout=15, retries=2)
            ok = st < 400
        except Exception:
            ok = False
        _website_cache[url] = ok
    return _website_cache[url]


def norm_website(raw: str | None, check_alive: bool = True) -> str | None:
    s = _first_token(raw)
    if not s:
        return None
    p = _as_url(s)
    if not p:
        return None
    host = _host(p)
    if not re.fullmatch(r"[a-z0-9\-]+(\.[a-z0-9\-]+)+", host):
        return None
    if any(_host_is(host, d) for d in NON_PERSONAL_HOSTS):
        return None
    url = f"https://{p.netloc.lower()}"
    if check_alive and not _website_alive(url):
        return None
    return url


_tiktok_cache: dict[str, bool] = {}


def _tiktok_exists(url: str) -> bool:
    """TikTok answers 200 for every handle; a real account embeds its uniqueId in the page data."""
    if url not in _tiktok_cache:
        handle = url.rsplit("@", 1)[-1]
        try:
            _, _, body = fetch_url(url, timeout=20, retries=2)
            _tiktok_cache[url] = f'"uniqueId":"{handle}"'.lower() in body.decode("utf-8", "replace").lower()
        except Exception:
            _tiktok_cache[url] = False
    return _tiktok_cache[url]


def norm_tiktok_live(raw: str | None) -> str | None:
    url = norm_tiktok(raw)
    return url if url and _tiktok_exists(url) else None


NORMALIZERS = {
    "twitter": norm_twitter,
    "facebook": norm_facebook,
    "instagram": norm_instagram,
    "linkedin": norm_linkedin,
    "bluesky": norm_bluesky,
    "tiktok": norm_tiktok_live,
    "youtube": norm_youtube,
    "website_url": norm_website,
    "ballotpedia_url": norm_ballotpedia,
}


def classify_url(url: str) -> tuple[str, str] | None:
    """Map an arbitrary profile URL to (column, canonical value)."""
    for col in ("twitter", "facebook", "instagram", "linkedin", "bluesky", "tiktok", "youtube", "ballotpedia_url"):
        val = NORMALIZERS[col](url)
        if val:
            return col, val
    val = norm_website(url)
    return ("website_url", val) if val else None


# ---------------------------------------------------------------------------
# Sources
# ---------------------------------------------------------------------------

def name_tokens(leg: dict[str, Any]) -> tuple[set[str], set[str]]:
    """Return (given-name variants, all name tokens) of >= 3 letters for ownership checks."""
    given: set[str] = set()
    for raw in [leg.get("first_name"), leg.get("nickname"), *re.findall(r'"([^"]+)"', leg.get("name") or "")]:
        tok = _alpha(raw)
        if tok:
            given.add(tok)
            for group in NICKNAME_GROUPS:
                if tok in group:
                    given |= group
    tokens = {t for t in given if len(t) >= 3}
    for raw in re.split(r"[\s\-]+", f"{leg.get('last_name') or ''} {leg.get('name') or ''}"):
        tok = _alpha(raw)
        if len(tok) >= 3:
            tokens.add(tok)
    return given, tokens


def owned_by(col: str, url: str, leg: dict[str, Any]) -> bool:
    """A social handle must carry the legislator's name; websites/Ballotpedia are checked elsewhere."""
    if col in ("website_url", "ballotpedia_url", "linkedin"):
        return True
    if "profile.php?id=" in url:
        return True
    slug = urllib.parse.urlparse(url).path.rstrip("/").rsplit("/", 1)[-1].lstrip("@").lower()
    given, tokens = name_tokens(leg)
    initials = "".join(_alpha(w)[:1] for w in re.split(r"[\s\-]+", re.sub(r'"[^"]*"', "", leg.get("name") or "")) if _alpha(w))
    if not any(t in _alpha(slug) for t in tokens) and not (len(initials) >= 3 and _alpha(slug).startswith(initials)):
        return False
    # Facebook personal profiles look like first.last(.NN); the first part must be the member's given name.
    m = re.fullmatch(r"([a-z]+)\.[a-z.]+?(\.\d+)?", slug)
    if col == "facebook" and m and _alpha(leg.get("last_name")) in slug:
        return m.group(1) in given
    return True


CANDIDATE_COLS = {
    "twitter": "social_twitter",
    "facebook": "social_facebook",
    "instagram": "social_instagram",
    "linkedin": "social_linkedin",
    "bluesky": "social_bluesky",
    "tiktok": "social_tiktok",
    "website_url": "campaign_website",
    "ballotpedia_url": "ballotpedia_url",
}


def candidate_office_matches(office: str | None, chamber: str) -> bool:
    o = (office or "").lower()
    if chamber == "lower":
        return "state rep" in o or "state house" in o
    return "state sen" in o


def load_candidates(client: MoydClient, leg_ids: set[str]) -> dict[str, list[dict[str, Any]]]:
    rows = client.postgrest_get_all(
        "candidates",
        select="id,legislator_id,office,election_year," + ",".join(CANDIDATE_COLS.values()),
        params={"legislator_id": "not.is.null", "order": "election_year.desc.nullslast,updated_at.desc"},
    )
    out: dict[str, list[dict[str, Any]]] = {}
    for r in rows:
        if r["legislator_id"] in leg_ids:
            out.setdefault(r["legislator_id"], []).append(r)
    return out


def ensure_openstates(path: Path) -> Path:
    data = path / "data" / "mo"
    if data.exists():
        subprocess.run(["git", "-C", str(path), "pull", "-q", "--depth", "1"], check=False)
        return data
    path.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        ["git", "clone", "-q", "--depth", "1", "--filter=blob:none", "--sparse", OPENSTATES_REPO, str(path)],
        check=True,
    )
    subprocess.run(["git", "-C", str(path), "sparse-checkout", "set", "data/mo"], check=True)
    return data


def load_openstates(data_dir: Path) -> tuple[dict[str, dict[str, Any]], dict[tuple[str, str], list[dict[str, Any]]]]:
    """Index openstates people by ocd-person id and by current (chamber, district)."""
    by_id: dict[str, dict[str, Any]] = {}
    by_seat: dict[tuple[str, str], list[dict[str, Any]]] = {}
    for sub in ("legislature", "retired"):
        for f in sorted((data_dir / sub).glob("*.yml")):
            doc = yaml.safe_load(f.read_text(encoding="utf-8")) or {}
            doc["_file"] = f"data/mo/{sub}/{f.name}"
            by_id[doc.get("id", "")] = doc
            if sub != "legislature":
                continue
            for role in doc.get("roles") or []:
                if role.get("end_date") or role.get("type") not in ("lower", "upper"):
                    continue
                by_seat.setdefault((role["type"], str(int(str(role["district"])))), []).append(doc)
    return by_id, by_seat


def _alpha(s: str | None) -> str:
    return re.sub(r"[^a-z]", "", (s or "").lower())


def match_openstates(leg: dict[str, Any], by_id: dict, by_seat: dict) -> dict[str, Any] | None:
    pid = leg.get("openstates_person_id")
    if pid and pid in by_id:
        return by_id[pid]
    last = _alpha(leg.get("last_name"))
    for doc in by_seat.get((leg["chamber"], str(leg["district"])), []):
        if last and last == _alpha(doc.get("family_name")):
            return doc
    return None


def openstates_values(doc: dict[str, Any]) -> list[tuple[str, str, str]]:
    """Return (column, value, ref) tuples from openstates ids/links/sources."""
    out: list[tuple[str, str, str]] = []
    ids = doc.get("ids") or {}
    for key, col in (("twitter", "twitter"), ("facebook", "facebook"), ("instagram", "instagram"), ("youtube", "youtube")):
        raw = ids.get(key)
        if not raw:
            continue
        if col == "facebook" and not str(raw).startswith("http"):
            raw = f"https://www.facebook.com/{raw}"
        if col == "youtube" and not str(raw).startswith("http"):
            raw = f"https://www.youtube.com/{raw if str(raw).startswith('@') else 'channel/' + str(raw)}"
        val = NORMALIZERS[col](str(raw))
        if val:
            out.append((col, val, f"{doc['_file']}#ids.{key}"))
    for section in ("links", "sources"):
        for item in doc.get(section) or []:
            url = (item or {}).get("url") or ""
            got = classify_url(url)
            if got:
                out.append((got[0], got[1], f"{doc['_file']}#{section}"))
    return out


def wikipedia_url(doc: dict[str, Any] | None) -> str | None:
    for section in ("sources", "links"):
        for item in (doc or {}).get(section) or []:
            url = (item or {}).get("url") or ""
            if re.match(r"^https://en\.wikipedia\.org/wiki/[^/#?]+$", url):
                return url
    return None


class Ballotpedia:
    """Polite Ballotpedia reader that stands down when the WAF challenge is served."""

    def __init__(self) -> None:
        self.blocked = False
        self.challenges = 0
        self.last = 0.0

    def fetch(self, url: str) -> str | None:
        if self.blocked:
            return None
        wait = 1.1 - (time.time() - self.last)
        if wait > 0:
            time.sleep(wait)
        self.last = time.time()
        try:
            st, hdrs, body = fetch_url(url, timeout=20, retries=2, headers={"User-Agent": BALLOTPEDIA_UA})
        except Exception:
            return None
        if hdrs.get("x-amzn-waf-action") or (st == 202 and not body):
            self.challenges += 1
            if self.challenges >= 3:
                self.blocked = True
            return None
        return body.decode("utf-8", errors="replace") if st == 200 else None

    @staticmethod
    def confirms(page: str, chamber: str, district: str) -> bool:
        text = re.sub(r"\s+", " ", html_lib.unescape(re.sub(r"<[^>]+>", " ", page)))
        body = "Missouri House of Representatives" if chamber == "lower" else "Missouri State Senate"
        return re.search(rf"{body} District {int(district)}\b", text) is not None

    @staticmethod
    def contact_links(page: str) -> list[tuple[str, str]]:
        out: list[tuple[str, str]] = []
        for href, label in re.findall(r'<a[^>]+href="(https?://[^"]+)"[^>]*>(.*?)</a>', page, re.S | re.I):
            text = re.sub(r"\s+", " ", html_lib.unescape(re.sub(r"<[^>]+>", " ", label))).strip().lower()
            if not re.match(r"^(campaign|official|personal) (website|facebook|twitter|x|instagram|youtube|linkedin|tiktok|bluesky)$", text):
                continue
            got = classify_url(html_lib.unescape(href))
            if got:
                out.append(got)
        return out


# ---------------------------------------------------------------------------
# Biography composition
# ---------------------------------------------------------------------------

def _join_list(items: list[str]) -> str:
    if len(items) <= 1:
        return "".join(items)
    if len(items) == 2:
        return f"{items[0]} and {items[1]}"
    return ", ".join(items[:-1]) + f" and {items[-1]}"


def _area_phrase(counties: list[str]) -> str:
    whole = [c for c in counties if not c.lower().startswith("part of")]
    parts = [c[0].lower() + c[1:] for c in counties if c.lower().startswith("part of")]
    bits: list[str] = []
    if whole:
        bits.append(f"{_join_list(whole)} {'County' if len(whole) == 1 else 'counties'}")
    bits.extend(parts)
    return _join_list(bits)


def _ordinal(n: int) -> str:
    suffix = "th" if 10 <= n % 100 <= 20 else {1: "st", 2: "nd", 3: "rd"}.get(n % 10, "th")
    return f"{n}{suffix}"


def compose_bio(leg: dict[str, Any], wiki_extract: str | None) -> str | None:
    extras = leg.get("extras") or {}
    name = (leg.get("name") or "").strip()
    last = (leg.get("last_name") or name.split()[-1]).strip()
    party = {"Democratic": "a Democrat", "Republican": "a Republican", "Independent": "an independent"}.get(
        leg.get("party") or "", None
    )
    district = int(leg["district"])
    counties = [c for c in (extras.get("counties") or []) if isinstance(c, str) and c.strip()]
    hometown = HOMETOWN_FIXES.get(extras.get("hometown") or "", extras.get("hometown"))
    area = _area_phrase(counties)

    if leg["chamber"] == "lower":
        lead = f"Representative {name}"
        seat = f"District {district} in the Missouri House of Representatives"
        body_name = "the Missouri House"
    else:
        lead = f"Senator {name}"
        seat = f"the {_ordinal(district)} Senatorial District in the Missouri Senate"
        body_name = "the Missouri Senate"

    who = f"{lead}, {party}" if party else lead
    if hometown:
        who += f" from {hometown}"
    if area:
        seat = seat.replace(" in the Missouri", f" ({area}) in the Missouri", 1)
    s1 = f"{who}, represents {seat}."
    sentences = [s1]

    fey = leg.get("first_elected_year")
    if isinstance(fey, int):
        if leg["chamber"] == "lower" and fey < 2026:
            sentences.append(f"{last} was first elected to {body_name} in {fey} and returns for the 104th General Assembly.")
        else:
            sentences.append(f"{last} was elected to {body_name} in {'November ' if fey % 2 == 0 else ''}{fey}.")
    if leg.get("leadership_role"):
        sentences.append(f"{last} serves as {leg['leadership_role']}.")

    bio = " ".join(sentences)
    if wiki_extract:
        wiki_sents = re.split(r"(?<=[.!?])\s+", wiki_extract.strip())
        bio += "\n\n" + " ".join(wiki_sents[:3])
    return bio if len(bio) > 80 else None


def wikipedia_extract(url: str) -> str | None:
    title = url.rsplit("/", 1)[-1]
    api = f"https://en.wikipedia.org/api/rest_v1/page/summary/{title}"
    try:
        st, _, body = fetch_url(api, timeout=20, retries=2, headers={"User-Agent": WIKI_UA, "Accept": "application/json"})
    except Exception:
        return None
    if st != 200:
        return None
    data = json.loads(body.decode("utf-8"))
    if data.get("type") != "standard":
        return None
    extract = (data.get("extract") or "").strip()
    return extract if "Missouri" in extract else None


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dry-run", action="store_true", help="compute and print changes without writing")
    ap.add_argument("--openstates-dir", type=Path, default=OPENSTATES_DIR)
    ap.add_argument("--skip-ballotpedia", action="store_true")
    args = ap.parse_args()

    client = MoydClient()
    legs = client.postgrest_get_all(
        "legislation_legislators",
        select="id,name,first_name,last_name,nickname,chamber,district,party,openstates_person_id,"
        "legislature_url,biography,extras,first_elected_year,leadership_role," + ",".join(SOCIAL_COLS),
        params={"is_current": "eq.true", "order": "chamber.asc,district.asc"},
    )
    print(f"current legislators: {len(legs)}")
    cands = load_candidates(client, {l["id"] for l in legs})
    by_id, by_seat = load_openstates(ensure_openstates(args.openstates_dir))
    bp = Ballotpedia()

    stats: dict[str, int] = {c: 0 for c in (*SOCIAL_COLS, "biography")}
    unfilled_bio: list[str] = []
    written = 0

    for leg in legs:
        fill: dict[str, Any] = {}
        prov: dict[str, Any] = {}

        def offer(col: str, val: str | None, source: str, ref: str) -> None:
            if val and leg.get(col) is None and col not in fill and owned_by(col, val, leg):
                fill[col] = val
                prov[col] = {"source": source, "ref": ref}

        # 1. candidates
        for c in cands.get(leg["id"], []):
            if not candidate_office_matches(c.get("office"), leg["chamber"]):
                continue
            for col, ccol in CANDIDATE_COLS.items():
                offer(col, NORMALIZERS[col](c.get(ccol)), "candidates", f"candidates.id={c['id']}")

        # 2. openstates
        doc = match_openstates(leg, by_id, by_seat)
        if doc:
            for col, val, ref in openstates_values(doc):
                offer(col, val, "openstates", ref)

        # 3. Ballotpedia profile page
        bp_url = leg.get("ballotpedia_url") or fill.get("ballotpedia_url")
        guessed = False
        if not bp_url and leg.get("first_name") and leg.get("last_name"):
            bp_url = f"https://ballotpedia.org/{leg['first_name'].strip()}_{leg['last_name'].strip()}".replace(" ", "_")
            guessed = True
        if bp_url and not args.skip_ballotpedia and not bp.blocked:
            page = bp.fetch(bp_url)
            if page and (not guessed or Ballotpedia.confirms(page, leg["chamber"], leg["district"])):
                if guessed:
                    offer("ballotpedia_url", bp_url, "ballotpedia", bp_url)
                for col, val in Ballotpedia.contact_links(page):
                    offer(col, val, "ballotpedia", bp_url)

        # 4. biography
        bio = leg.get("biography")
        if bio is None or len(bio.strip()) <= 80:
            wiki = wikipedia_url(doc)
            extract = wikipedia_extract(wiki) if wiki else None
            new_bio = compose_bio(leg, extract)
            if new_bio:
                fill["biography"] = new_bio
                refs = [leg.get("legislature_url") or "house.mo.gov/senate.mo.gov roster"]
                if extract:
                    refs.append(wiki)
                prov_bio = {"source": "official_roster" + ("+wikipedia" if extract else ""), "refs": refs}
            else:
                unfilled_bio.append(leg["name"])

        if not fill:
            continue
        for col in fill:
            stats[col] += 1
        extras = dict(leg.get("extras") or {})
        if prov:
            merged = dict(extras.get("social_sources") or {})
            merged.update(prov)
            extras["social_sources"] = merged
        if "biography" in fill:
            extras["bio_source"] = prov_bio
        payload = {**fill, "extras": extras}

        label = f"{leg['chamber']} {leg['district']:>3} {leg['name']}"
        print(f"{label}: " + ", ".join(f"{k}={v if k != 'biography' else repr(v[:60]) + '...'}" for k, v in fill.items()))
        if not args.dry_run:
            client.postgrest_patch(
                "legislation_legislators",
                {"id": f"eq.{leg['id']}", "is_current": "eq.true"},
                payload,
            )
        written += 1

    print("\nfilled per column:", json.dumps(stats))
    bp_state = "skipped (--skip-ballotpedia)" if args.skip_ballotpedia else (
        "blocked by WAF challenge, pass skipped" if bp.blocked else "reachable")
    print(f"ballotpedia: {bp_state}")
    print(f"bios not filled: {unfilled_bio}")
    print(f"rows {'that would be ' if args.dry_run else ''}updated: {written}")


if __name__ == "__main__":
    main()
