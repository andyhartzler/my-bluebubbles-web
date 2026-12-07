#!/usr/bin/env python3
"""Sync and verify portrait photos for all 197 current 104th GA Missouri legislators.

Portrait resolution priority per legislator (100% genuine, verified sources only):
  1. Official MO House 271 XML <PhotoLink> (102 House members -> <uuid>.png, clean image/png)
  2. Existing verified Supabase Storage portrait for returning Senators (22) and
     House->Senate movers (6) — re-fetching from senate.mo.gov over IPv4 if missing/corrupt
  3. Verified non-unavatar.io public.candidates.photo_url for remaining incoming freshmen
     & non-House Senators (uploaded to unique <legislator_uuid>.<ext> path — NEVER reusing
     an outgoing legislator's storage path)
  4. Verified external authoritative sources (Ballotpedia, Missouri local press, official
     campaign Facebook pages via Playwright og:image) for freshmen lacking XML/candidate photos
     or whose candidate photo is an unavatar.io proxy.

Sets BOTH photo_storage_path AND exact matching Supabase Storage public photo_url on all
197 current rows, then runs a full live HTTP + storage.objects + T2-P-06 + SHA-256 uniqueness
verification pass.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import re
import sys
from typing import Any

from common import (
    STORAGE_PUBLIC_PREFIX,
    MoydClient,
    fetch_url,
    normalize_district,
    sha256_bytes,
    sql_quote,
    validate_and_prepare_image,
)
from reconcile_104th_roster import (
    SENATE_104TH,
    fetch_house_271_members,
    parse_senate_member_page,
)

# Verified external authoritative portrait sources for the 6 House freshmen
# (5 lacking XML & candidates.photo_url + Dist 52 Israel Baeza replacing unavatar.io).
# Each image was visually verified to be an authentic portrait of the legislator.
EXTERNAL_PORTRAIT_SOURCES: dict[tuple[str, str], dict[str, str]] = {
    ("lower", "2"): {
        "kind": "direct",
        "url": "https://www.kttn.com/wp-content/uploads/2026/04/Phil-Fox-Headshot.webp",
        "provenance": "KTTN 92.3 FM campaign announcement article (Educator Phil Fox seeks Missouri House District 2 seat)",
    },
    ("lower", "3"): {
        "kind": "playwright_og",
        "page_url": "https://www.facebook.com/profile.php?id=61573473740354",
        "provenance": "Official Campaign Facebook page (Citizens to Elect Jeremy Mosley, linked from Ballotpedia)",
    },
    ("lower", "52"): {
        "kind": "direct",
        "url": "https://themissouritimes.com/wp-content/uploads/2025/05/Baeza-PR-Photo-2.jpeg",
        "provenance": "The Missouri Times candidacy announcement press release (replaces unavatar.io)",
    },
    ("lower", "81"): {
        "kind": "direct",
        "url": "https://s3.amazonaws.com/ballotpedia-api4/files/James_Lappe.png",
        "provenance": "Ballotpedia official Candidate Connection portrait (https://ballotpedia.org/James_Lappe)",
    },
    ("lower", "149"): {
        "kind": "playwright_og",
        "page_url": "https://www.facebook.com/profile.php?id=61585297422925",
        "provenance": "Official Campaign Facebook page (Scott Crumpecker for State Representative, linked from Ballotpedia)",
    },
    ("lower", "161"): {
        "kind": "direct",
        "url": "https://main.zimmer.marketing/api/files/pbc_2277182861/b46adbg46mbxu22/979886_b1_be8_c_43_d5_80_e1_9249187_e902_a_wxij7wx8hw.jpg?thumb=1200x1200",
        "provenance": "Newstalk KZRG candidate profile (https://www.newstalkkzrg.com/elections/candidate/louise-secker/)",
    },
}

IMG_CT_RE = re.compile(r"^image/(jpeg|jpg|png|webp)$", re.IGNORECASE)


def _fetch_playwright_og_images(targets: dict[tuple[str, str], str]) -> dict[tuple[str, str], str]:
    """Resolve fresh og:image URLs from public campaign pages via headless Chromium."""
    if not targets:
        return {}
    from playwright.sync_api import sync_playwright

    resolved: dict[tuple[str, str], str] = {}
    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True)
        ctx = browser.new_context(
            user_agent=(
                "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
                "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
            )
        )
        page = ctx.new_page()
        for key, page_url in targets.items():
            page.goto(page_url, wait_until="domcontentloaded", timeout=25000)
            page.wait_for_timeout(1800)
            og = page.evaluate(
                """() => {
                    const m = document.querySelector('meta[property="og:image"]');
                    return m ? m.getAttribute('content') : null;
                }"""
            )
            if not og:
                raise RuntimeError(f"Could not extract og:image from {page_url}")
            resolved[key] = og
        browser.close()
    return resolved


def main() -> int:
    parser = argparse.ArgumentParser(description="Sync & verify all 197 104th GA legislator portraits")
    parser.add_argument("--force-house-xml", action="store_true", help="Re-upload all 102 House XML photos even if already in storage")
    args = parser.parse_args()

    client = MoydClient()

    print("[1/5] Fetching current 104th GA legislators, former paths, and candidate photo URLs...")
    all_legs = client.sql_query(
        """
        SELECT l.id, l.name, l.chamber, l.district, l.is_current,
               l.photo_storage_path, l.photo_url,
               (
                 SELECT c.photo_url
                 FROM public.candidates c
                 WHERE c.legislator_id = l.id
                   AND length(btrim(coalesce(c.photo_url, ''))) > 0
                 ORDER BY (c.photo_url NOT ILIKE '%unavatar%') DESC, c.updated_at DESC
                 LIMIT 1
               ) AS cand_photo_url
        FROM public.legislation_legislators l
        ORDER BY l.chamber, l.district::int, l.name;
        """
    )
    current_legs = [r for r in all_legs if r.get("is_current") is True]
    former_legs = [r for r in all_legs if r.get("is_current") is not True]
    if len(current_legs) != 197:
        raise RuntimeError(f"Expected 197 current legislators, found {len(current_legs)}")

    # Track outgoing storage paths per (chamber, district) so we NEVER reuse one (T2-P-06)
    former_paths_by_seat: dict[tuple[str, str], set[str]] = {}
    for f in former_legs:
        p = (f.get("photo_storage_path") or "").strip()
        if p:
            former_paths_by_seat.setdefault((f["chamber"], normalize_district(f["district"])), set()).add(p)

    print("[2/5] Fetching MO House 271 XML <PhotoLink> entries (102 official portraits)...")
    house_271 = fetch_house_271_members()
    house_photo_links = {
        r["district"]: r["photo_link"] for r in house_271 if r.get("photo_link")
    }
    senate_id_by_dist = {s["district"]: s for s in SENATE_104TH}
    print(f"      Found {len(house_photo_links)} House XML <PhotoLink> URLs.")

    # Resolve any Playwright og:image targets needed
    pw_targets = {
        k: v["page_url"]
        for k, v in EXTERNAL_PORTRAIT_SOURCES.items()
        if v["kind"] == "playwright_og"
    }
    pw_resolved = _fetch_playwright_og_images(pw_targets)

    print("[3/5] Downloading, validating (Pillow), and uploading portraits to legislator-photos...")
    updates: list[tuple[str, str, str, str]] = []  # (leg_id, storage_path, photo_url, source_tag)
    stats: dict[str, int] = {}

    def _process_one(leg: dict[str, Any]) -> tuple[str, str, str, str]:
        lid = leg["id"]
        ch = leg["chamber"]
        dist = normalize_district(leg["district"])
        seat = (ch, dist)
        cur_path = (leg.get("photo_storage_path") or "").strip()
        forbidden = former_paths_by_seat.get(seat, set())

        # Case A: House member with official 271 XML <PhotoLink> (102 members)
        if ch == "lower" and dist in house_photo_links:
            target_path = f"{lid}.png"
            if target_path in forbidden:
                target_path = f"104th_{lid}.png"
            need_upload = args.force_house_xml or (cur_path != target_path)
            if not need_upload:
                # Verify existing storage object returns clean 200 image/* >= 1KB
                pub_u = client.storage_public_url(target_path)
                st, hdrs, body = fetch_url(pub_u, timeout=15, retries=2)
                ct = hdrs.get("content-type", "").split(";", 1)[0].strip().lower()
                if st != 200 or not IMG_CT_RE.match(ct) or len(body) < 1000:
                    need_upload = True
            if need_upload:
                st, _, raw = fetch_url(house_photo_links[dist], timeout=25, retries=4)
                if st != 200:
                    raise RuntimeError(f"House XML photo HTTP {st} for D{dist} {leg['name']}")
                img_bytes, ext, mime, _ = validate_and_prepare_image(raw)
                target_path = f"{lid}.{ext}" if f"{lid}.{ext}" not in forbidden else f"104th_{lid}.{ext}"
                pub_url = client.storage_upload(target_path, img_bytes, mime)
                return lid, target_path, pub_url, "house_xml_uploaded"
            return lid, target_path, client.storage_public_url(target_path), "house_xml_verified"

        # Case B: Returning Senator or House->Senate mover with existing valid storage path
        if ch == "upper" and cur_path and cur_path not in forbidden:
            pub_u = client.storage_public_url(cur_path)
            st, hdrs, body = fetch_url(pub_u, timeout=20, retries=3)
            ct = hdrs.get("content-type", "").split(";", 1)[0].strip().lower()
            if st == 200 and IMG_CT_RE.match(ct) and len(body) >= 1000:
                try:
                    validate_and_prepare_image(body)
                    return lid, cur_path, pub_u, "senate_existing_verified"
                except ValueError:
                    pass
            # Re-fetch from senate.mo.gov for returning Senators if existing object was invalid
            s_meta = senate_id_by_dist.get(dist)
            if s_meta and s_meta["kind"] in ("holdover", "reelected"):
                live = parse_senate_member_page(s_meta["senate_id"])
                if live.get("portrait_url"):
                    st2, _, raw2 = fetch_url(live["portrait_url"], force_ipv4=True, timeout=25, retries=4)
                    if st2 == 200:
                        img_bytes, ext, mime, _ = validate_and_prepare_image(raw2)
                        new_path = cur_path if cur_path.endswith(f".{ext}") else f"{lid}.{ext}"
                        pub_url = client.storage_upload(new_path, img_bytes, mime)
                        return lid, new_path, pub_url, "senate_live_reuploaded"

        # Case C: Verified external authoritative override (the 6 freshmen: 5 missing + Israel Baeza)
        if seat in EXTERNAL_PORTRAIT_SOURCES:
            spec = EXTERNAL_PORTRAIT_SOURCES[seat]
            src_url = pw_resolved[seat] if spec["kind"] == "playwright_og" else spec["url"]
            st, _, raw = fetch_url(src_url, timeout=25, retries=4)
            if st != 200:
                raise RuntimeError(f"External portrait HTTP {st} for {seat} {leg['name']}: {src_url}")
            img_bytes, ext, mime, _ = validate_and_prepare_image(raw)
            target_path = f"{lid}.{ext}"
            if target_path in forbidden:
                target_path = f"104th_{lid}.{ext}"
            pub_url = client.storage_upload(target_path, img_bytes, mime)
            return lid, target_path, pub_url, f"external_{spec['kind']}"

        # Case D: Verified candidate photo (non-unavatar.io)
        cand_url = (leg.get("cand_photo_url") or "").strip()
        if cand_url and "unavatar.io" not in cand_url.lower():
            # If already uploaded to <lid>.* on a prior run, verify and keep
            if cur_path and cur_path.startswith(lid) and cur_path not in forbidden:
                pub_u = client.storage_public_url(cur_path)
                st, hdrs, body = fetch_url(pub_u, timeout=15, retries=2)
                ct = hdrs.get("content-type", "").split(";", 1)[0].strip().lower()
                if st == 200 and IMG_CT_RE.match(ct) and len(body) >= 1000:
                    return lid, cur_path, pub_u, "candidate_already_synced"

            st, _, raw = fetch_url(cand_url, timeout=25, retries=4)
            if st != 200:
                raise RuntimeError(f"Candidate photo HTTP {st} for {seat} {leg['name']}: {cand_url}")
            img_bytes, ext, mime, _ = validate_and_prepare_image(raw)
            target_path = f"{lid}.{ext}"
            if target_path in forbidden:
                target_path = f"104th_{lid}.{ext}"
            pub_url = client.storage_upload(target_path, img_bytes, mime)
            return lid, target_path, pub_url, "candidate_uploaded"

        raise RuntimeError(f"No verified portrait source found for {ch} D{dist} {leg['name']} (id={lid})")

    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        for res in pool.map(_process_one, current_legs):
            updates.append(res)
            stats[res[3]] = stats.get(res[3], 0) + 1

    print(f"      Processed {len(updates)}/197 portraits: {json.dumps(stats)}")

    print("[4/5] Updating photo_storage_path & photo_url on all 197 current rows...")
    stmts = [
        f"UPDATE public.legislation_legislators SET "
        f"photo_storage_path = {sql_quote(path)}, "
        f"photo_url = {sql_quote(url)}, "
        f"updated_at = NOW() "
        f"WHERE id = {sql_quote(lid)};"
        for lid, path, url, _ in updates
    ]
    client.sql_query("BEGIN;\n" + "\n".join(stmts) + "\nCOMMIT;")

    print("[5/5] Running full built-in portrait verification pass (197/197 HTTP + Storage + T2-P-06 + SHA-256)...")
    missing_obj = client.sql_query(
        """
        SELECT l.name, l.chamber, l.district, l.photo_storage_path
        FROM public.legislation_legislators l
        LEFT JOIN storage.objects o
          ON o.bucket_id = 'legislator-photos'
         AND o.name = l.photo_storage_path
        WHERE l.is_current = true
          AND (l.photo_storage_path IS NULL OR btrim(l.photo_storage_path) = '' OR o.id IS NULL);
        """
    )

    refreshed = client.sql_query(
        """
        SELECT id, name, chamber, district, is_current, photo_storage_path, photo_url
        FROM public.legislation_legislators
        ORDER BY chamber, district::int, name;
        """
    )
    curr_after = [r for r in refreshed if r.get("is_current") is True]
    former_after = [r for r in refreshed if r.get("is_current") is not True]

    # Live HTTP GET + SHA-256 uniqueness across all 197
    def _verify_one(r: dict[str, Any]) -> dict[str, Any]:
        u = str(r.get("photo_url") or "")
        p = str(r.get("photo_storage_path") or "")
        exact = bool(p) and u == f"{STORAGE_PUBLIC_PREFIX}{p}"
        st, hdrs, body = fetch_url(u, timeout=20, retries=3)
        ct_raw = hdrs.get("content-type", "")
        ct = ct_raw.split(";", 1)[0].strip().lower()
        ok = exact and st == 200 and bool(IMG_CT_RE.match(ct)) and len(body) >= 1000
        return {
            "label": f"{r['chamber']}-{r['district']}-{r['name']}",
            "ok": ok,
            "status": st,
            "ct": ct_raw,
            "size": len(body),
            "sha256": sha256_bytes(body) if ok else None,
        }

    verified: list[dict[str, Any]] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=16) as pool:
        for res in pool.map(_verify_one, curr_after):
            verified.append(res)

    failed = [v for v in verified if not v["ok"]]
    sha_groups: dict[str, list[str]] = {}
    for v in verified:
        if v["sha256"]:
            sha_groups.setdefault(v["sha256"], []).append(v["label"])
    dup_shas = {h: labels for h, labels in sha_groups.items() if len(labels) > 1}

    curr_by_seat = {(r["chamber"], normalize_district(r["district"])): r for r in curr_after}
    shared_with_outgoing = []
    replaced_seats = 0
    for f in former_after:
        seat = (f["chamber"], normalize_district(f["district"]))
        c = curr_by_seat.get(seat)
        if not c:
            continue
        replaced_seats += 1
        if c.get("photo_storage_path") and c.get("photo_storage_path") == f.get("photo_storage_path"):
            shared_with_outgoing.append((seat, c["name"], f["name"], c["photo_storage_path"]))

    print(
        f"VERIFICATION SUMMARY:\n"
        f"  Current legislators        : {len(curr_after)}/197\n"
        f"  Missing storage.objects    : {len(missing_obj)}\n"
        f"  Live HTTP 200 image >=1KB  : {len(verified) - len(failed)}/{len(verified)}\n"
        f"  Unique portrait SHA-256s   : {len(sha_groups)}/{len(verified)} (duplicate groups: {len(dup_shas)})\n"
        f"  Replaced seats checked     : {replaced_seats} (shared with outgoing: {len(shared_with_outgoing)})"
    )
    if failed:
        print("  FAILED HTTP:", failed[:10])
    if dup_shas:
        print("  DUPLICATE SHA-256:", list(dup_shas.values())[:10])
    if shared_with_outgoing:
        print("  SHARED OUTGOING PATHS:", shared_with_outgoing[:10])

    ok_all = (
        len(curr_after) == 197
        and len(missing_obj) == 0
        and len(failed) == 0
        and len(sha_groups) == 197
        and len(dup_shas) == 0
        and replaced_seats >= 50
        and len(shared_with_outgoing) == 0
    )
    return 0 if ok_all else 1


if __name__ == "__main__":
    sys.exit(main())
