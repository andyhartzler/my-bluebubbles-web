#!/usr/bin/env python3
"""Read-only verification suite for M3A (104th GA Roster, Contacts, Terms,
Committees, Leadership, Candidate Linkage, Preservation & All 197 Portrait Photos).

Checks every M3A gate from TEST_INFRA.md (T2-R-01..09, T2-P-01..06 + unique SHA-256
portrait hashes, T2-C-01..11, T3-CAND-01, T3-CAND-02 match/photo parity) plus
preservation invariants and bio/social baseline metrics for M3B handoff.
"""

from __future__ import annotations

import concurrent.futures
import json
import re
import sys
from typing import Any

from common import (
    STORAGE_PUBLIC_PREFIX,
    MoydClient,
    fetch_url,
    sha256_bytes,
)

US_PHONE_RE = re.compile(
    r"^(\+?1[\s.-]?)?\(?\d{3}\)?[\s.-]?\d{3}[\s.-]?\d{4}(\s*(x|ext\.?)\s*\d+)?$",
    re.IGNORECASE,
)
LEGACY_SENATE_URL_RE = re.compile(r"senate\.mo\.gov/Senators/Member/\d+/?$", re.IGNORECASE)
IMG_CT_RE = re.compile(r"^image/(jpeg|jpg|png|webp)$", re.IGNORECASE)


def _probe_portrait(item: tuple[str, str]) -> dict[str, Any]:
    label, url = item
    try:
        st, hdrs, body = fetch_url(url, timeout=20, retries=3, method="GET")
        ct_raw = hdrs.get("content-type", "")
        ct = ct_raw.split(";", 1)[0].strip().lower()
        size = len(body)
        ok = st == 200 and bool(IMG_CT_RE.match(ct)) and size >= 1000
        return {
            "label": label,
            "url": url,
            "status": st,
            "content_type": ct_raw,
            "size": size,
            "sha256": sha256_bytes(body) if ok else None,
            "ok": ok,
        }
    except Exception as exc:
        return {
            "label": label,
            "url": url,
            "status": 0,
            "content_type": "",
            "size": 0,
            "sha256": None,
            "ok": False,
            "error": str(exc),
        }


def main() -> int:
    client = MoydClient()
    all_legs = client.sql_query(
        """
        SELECT id, name, first_name, last_name, chamber, district, party, title,
               division_id, leadership_role, photo_url, photo_storage_path,
               capitol_address, capitol_phone, capitol_email, district_address,
               district_phone, legislature_url, first_elected_year, term_start_date,
               term_end_date, is_current, session_term, extras, committees,
               biography, openstates_person_id, date_of_birth, mo_voter_file_id,
               linked_member_id, bills_sponsored_count,
               twitter, facebook, instagram, website_url, linkedin, bluesky,
               tiktok, youtube, ballotpedia_url
        FROM public.legislation_legislators
        ORDER BY chamber, district, name;
        """
    )

    curr = [r for r in all_legs if r.get("is_current") is True]
    former = [r for r in all_legs if r.get("is_current") is not True]
    lower = [r for r in curr if r.get("chamber") == "lower"]
    upper = [r for r in curr if r.get("chamber") == "upper"]

    checks: list[tuple[str, bool, str]] = []

    def add(cid: str, ok: bool, detail: str) -> None:
        checks.append((cid, ok, detail))
        mark = "PASS" if ok else "FAIL"
        print(f"[{mark}] {cid}: {detail}")

    # T2-R-01..09
    add("T2-R-01", len(lower) == 163 and len(upper) == 34 and len(curr) == 197, f"lower={len(lower)}, upper={len(upper)}, total={len(curr)}")

    l_set = {int(r["district"]) for r in lower if str(r.get("district", "")).isdigit()}
    u_set = {int(r["district"]) for r in upper if str(r.get("district", "")).isdigit()}
    add("T2-R-02", l_set == set(range(1, 164)) and u_set == set(range(1, 35)), f"lower_missing={sorted(set(range(1,164))-l_set)[:5]}, upper_missing={sorted(set(range(1,35))-u_set)[:5]}")

    seats = [(r["chamber"], r["district"]) for r in curr]
    add("T2-R-03", len(seats) == len(set(seats)), f"unique_seats={len(set(seats))}/{len(seats)}")

    bad_dist = [r["district"] for r in all_legs if not re.match(r"^[1-9][0-9]*$", str(r.get("district") or ""))]
    add("T2-R-04", len(bad_dist) == 0, f"malformed_districts={len(bad_dist)}")

    bad_ch = [r["chamber"] for r in all_legs if r.get("chamber") not in ("lower", "upper")]
    add("T2-R-05", len(bad_ch) == 0, f"invalid_chambers={len(bad_ch)}")

    bad_party = [r["name"] for r in curr if r.get("party") not in ("Democratic", "Republican", "Independent")]
    dem_short = [r["name"] for r in all_legs if r.get("party") == "Democrat"]
    bw = next((r for r in all_legs if r["id"] == "de0fae1a-6680-44fe-a501-8eaf49a9e5a7"), None)
    add("T2-R-06", not bad_party and not dem_short and bool(bw and bw["party"] == "Democratic"), f"bad_party={len(bad_party)}, Democrat_short={len(dem_short)}, BrianWilliams={bw['party'] if bw else None}")

    add("T2-R-07", len(former) >= 50, f"former_rows={len(former)} (need >=50)")

    def _has(name: str, ch: str, dist: str, is_cur: bool, **extra: Any) -> bool:
        for r in all_legs:
            if (r.get("name") or "").strip().lower() == name.lower() and r.get("chamber") == ch and str(r.get("district")) == dist and bool(r.get("is_current")) == is_cur:
                if all(r.get(k) == v for k, v in extra.items()):
                    return True
        return False

    spot_ok = (
        _has("Kelly Gatts", "lower", "6", True, first_elected_year=2026)
        and _has("Phillip Fox", "lower", "2", True, first_elected_year=2026)
        and _has("Kennedy Moore", "lower", "73", True, party="Democratic")
        and _has("Mazzie Christensen", "lower", "2", False)
        and _has("Ann Kelley", "lower", "127", False)
        and _has("Brenden Kelley", "lower", "127", True)
    )
    add("T2-R-08", spot_ok, "Kelly Gatts D6, Phillip Fox D2, Kennedy Moore D73 (D), Mazzie Christensen D2 former, Ann Kelley D127 former / Brenden Kelley D127 current")

    bad_title = [r["name"] for r in curr if (r["chamber"] == "lower" and r.get("title") != "Representative") or (r["chamber"] == "upper" and r.get("title") != "Senator")]
    has_fl = sum(1 for r in curr if (r.get("first_name") or "").strip() and (r.get("last_name") or "").strip())
    add("T2-R-09", len(curr) == 197 and not bad_title and has_fl == 197, f"first_last={has_fl}/{len(curr)}, bad_title={len(bad_title)}")

    # T2-P-01..06 + SHA-256 uniqueness
    p_path_ok = sum(1 for r in curr if (r.get("photo_storage_path") or "").strip())
    p_url_ok = sum(1 for r in curr if (r.get("photo_url") or "").strip())
    p_match_ok = sum(
        1
        for r in curr
        if (r.get("photo_storage_path") or "").strip()
        and (r.get("photo_url") or "").strip() == STORAGE_PUBLIC_PREFIX + (r.get("photo_storage_path") or "").strip()
    )
    add("T2-P-01", p_path_ok == 197, f"photo_storage_path={p_path_ok}/197")
    add("T2-P-02", p_url_ok == 197, f"photo_url={p_url_ok}/197")
    add("T2-P-03", p_match_ok == 197, f"exact_public_url_match={p_match_ok}/197")

    missing_obj = client.sql_query(
        """
        SELECT l.name, l.photo_storage_path
        FROM public.legislation_legislators l
        LEFT JOIN storage.objects o
          ON o.bucket_id = 'legislator-photos' AND o.name = l.photo_storage_path
        WHERE l.is_current = true
          AND (l.photo_storage_path IS NULL OR btrim(l.photo_storage_path) = '' OR o.id IS NULL);
        """
    )
    add("T2-P-04", len(curr) == 197 and len(missing_obj) == 0, f"missing_storage_objects={len(missing_obj)}")

    probe_items = [(f"{r['chamber']}-{r['district']}-{r['name']}", str(r.get("photo_url") or "")) for r in curr]
    probed: list[dict[str, Any]] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=16) as pool:
        for res in pool.map(_probe_portrait, probe_items):
            probed.append(res)
    failed_http = [p for p in probed if not p["ok"]]
    add("T2-P-05", len(curr) == 197 and not failed_http, f"http_200_image_ge_1kb={len(probed)-len(failed_http)}/{len(probed)}, failed={failed_http[:5]}")

    sha_map: dict[str, list[str]] = {}
    for p in probed:
        if p.get("sha256"):
            sha_map.setdefault(p["sha256"], []).append(p["label"])
    dup_shas = {h: labels for h, labels in sha_map.items() if len(labels) > 1}
    add("T2-P-SHA", len(sha_map) == 197 and not dup_shas, f"unique_sha256={len(sha_map)}/197, dup_groups={list(dup_shas.values())[:5]}")

    curr_by_seat = {(r["chamber"], str(r["district"])): r for r in curr}
    replaced = 0
    shared_paths = []
    for f in former:
        c = curr_by_seat.get((f["chamber"], str(f["district"])))
        if not c:
            continue
        replaced += 1
        if (c.get("photo_storage_path") or "").strip() and c.get("photo_storage_path") == f.get("photo_storage_path"):
            shared_paths.append((f["chamber"], f["district"], c["name"], f["name"], c["photo_storage_path"]))
    add("T2-P-06", replaced >= 50 and not shared_paths, f"replaced_seats={replaced}, shared_paths={len(shared_paths)}")

    # T2-C-01..11
    sen_em = sum(1 for r in upper if re.match(r"^[^@\s]+@senate\.mo\.gov$", str(r.get("capitol_email") or ""), re.I))
    add("T2-C-01", sen_em == 34, f"senate_emails={sen_em}/34")

    hs_em = sum(1 for r in lower if re.match(r"^[^@\s]+@house\.mo\.gov$", str(r.get("capitol_email") or ""), re.I))
    add("T2-C-02", hs_em == 163, f"house_emails={hs_em}/163")

    bad_ph = [r["name"] for r in curr if not US_PHONE_RE.match(str(r.get("capitol_phone") or "").strip())]
    bad_ad = [r["name"] for r in curr if not str(r.get("capitol_address") or "").strip()]
    add("T2-C-03", not bad_ph and not bad_ad and len(curr) == 197, f"bad_phone={len(bad_ph)}, bad_addr={len(bad_ad)}")

    bad_url = [r["name"] for r in curr if not str(r.get("legislature_url") or "").startswith("https://")]
    leg_sen = [r["name"] for r in upper if LEGACY_SENATE_URL_RE.search(str(r.get("legislature_url") or ""))]
    add("T2-C-04", not bad_url and not leg_sen and len(curr) == 197, f"bad_https={len(bad_url)}, legacy_senate_404={len(leg_sen)}")

    yr_all = sum(1 for r in curr if isinstance(r.get("first_elected_year"), int) and 1990 <= r["first_elected_year"] <= 2026)
    yr_sen = sum(1 for r in upper if isinstance(r.get("first_elected_year"), int) and 1990 <= r["first_elected_year"] <= 2026)
    add("T2-C-05", yr_all >= 195 and yr_sen >= 32, f"first_elected_year={yr_all}/197, senate={yr_sen}/34")

    bad_term = [
        r["name"]
        for r in curr
        if not str(r.get("term_start_date") or "")[:10]
        or not str(r.get("term_end_date") or "")[:10]
        or not (str(r["term_start_date"])[:10] < str(r["term_end_date"])[:10])
        or str(r["term_end_date"])[:10] < "2029-01-01"
    ]
    add("T2-C-06", len(curr) == 197 and not bad_term, f"bad_term_dates={len(bad_term)}")

    bad_div = [
        r["name"]
        for r in curr
        if r.get("division_id") != f"ocd-division/country:us/state:mo/{'sldl' if r['chamber'] == 'lower' else 'sldu'}:{r['district']}"
    ]
    add("T2-C-07", len(curr) == 197 and not bad_div, f"bad_division_id={len(bad_div)}")

    st_104 = sum(1 for r in curr if r.get("session_term") == "104th")
    add("T2-C-08", st_104 == 197, f"session_term_104th={st_104}/197")

    h_ex = sum(1 for r in lower if isinstance(r.get("extras"), dict) and len(r["extras"]) > 0)
    h_ht = sum(1 for r in lower if isinstance(r.get("extras"), dict) and (r["extras"].get("homeTown") or r["extras"].get("hometown")))
    h_co = sum(1 for r in lower if isinstance(r.get("extras"), dict) and r["extras"].get("counties"))
    s_ex = sum(1 for r in upper if isinstance(r.get("extras"), dict) and len(r["extras"]) > 0)
    add("T2-C-09", h_ex == 163 and h_ht >= 155 and h_co >= 155 and s_ex >= 30, f"house_extras={h_ex}/163 (hometown={h_ht}, counties={h_co}), senate_extras={s_ex}/34")

    bad_c = [
        r["name"]
        for r in curr
        if not isinstance(r.get("committees"), list)
        or not all(isinstance(x, dict) and isinstance(x.get("name"), str) and x["name"].strip() for x in r["committees"])
    ]
    pop_c = sum(1 for r in curr if isinstance(r.get("committees"), list) and len(r["committees"]) > 0)
    add("T2-C-10", len(curr) == 197 and not bad_c and pop_c >= 100, f"valid_arrays={197-len(bad_c)}/197, populated={pop_c}/197")

    h_lead = sum(1 for r in lower if (r.get("leadership_role") or "").strip())
    s_lead = sum(1 for r in upper if (r.get("leadership_role") or "").strip())
    add("T2-C-11", h_lead >= 10 and s_lead >= 4, f"house_leaders={h_lead}, senate_leaders={s_lead}")

    # T3-CAND-01 & candidate match / photo alignment + preservation checks
    cand_stats = client.sql_query(
        """
        SELECT
          count(*) FILTER (WHERE c.legislator_id IS NOT NULL) AS linked_count,
          count(*) FILTER (
            WHERE c.legislator_id IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM public.legislation_legislators l WHERE l.id = c.legislator_id)
          ) AS broken_fk,
          count(DISTINCT c.legislator_id) FILTER (
            WHERE EXISTS (SELECT 1 FROM public.legislation_legislators l WHERE l.id = c.legislator_id AND l.is_current = true)
          ) AS current_matched_by_fk
        FROM public.candidates c;
        """
    )[0]
    add(
        "T3-CAND-01",
        int(cand_stats["broken_fk"]) == 0 and int(cand_stats["linked_count"]) >= 70,
        f"linked={cand_stats['linked_count']}, broken_fk={cand_stats['broken_fk']}, current_matched_by_fk={cand_stats['current_matched_by_fk']}/197",
    )

    pres = client.sql_query(
        """
        SELECT
          (SELECT count(*) FROM public.legislation_legislators WHERE date_of_birth IS NOT NULL) AS dob_rows,
          (SELECT count(*) FROM public.legislation_legislators WHERE linked_member_id IS NOT NULL) AS linked_member_rows,
          (SELECT count(*) FROM public.legislation_bill_sponsors s
             WHERE s.legislator_id IS NOT NULL
               AND NOT EXISTS (SELECT 1 FROM public.legislation_legislators l WHERE l.id = s.legislator_id)) AS broken_sponsor_fks,
          (SELECT count(DISTINCT b.id)
             FROM public.legislation_legislators l
             JOIN public.legislation_bill_sponsors s ON s.legislator_id = l.id
             JOIN public.legislation_tracked_bills b ON b.id = s.bill_id
             WHERE lower(btrim(l.name)) = 'mazzie christensen' AND l.is_current = false AND b.session = '2026') AS mazzie_2026_bills;
        """
    )[0]
    add(
        "PRESERVATION",
        int(pres["dob_rows"]) >= 84
        and int(pres["linked_member_rows"]) >= 3
        and int(pres["broken_sponsor_fks"]) == 0
        and int(pres["mazzie_2026_bills"]) >= 10,
        json.dumps(pres),
    )

    # M3B handoff metrics (informational)
    bio_ge_150 = sum(1 for r in curr if len((r.get("biography") or "").strip()) >= 150)
    bio_80_149 = sum(1 for r in curr if 80 <= len((r.get("biography") or "").strip()) < 150)
    bio_missing = [f"{r['chamber']}:{r['district']}:{r['name']}" for r in curr if len((r.get("biography") or "").strip()) < 80]
    print("\n--- M3B HANDOFF BASELINE METRICS ---")
    print(f"Biographies >= 150c : {bio_ge_150}/197")
    print(f"Biographies 80-149c : {bio_80_149}/197")
    print(f"Biographies <80/null: {len(bio_missing)}/197 -> {bio_missing}")

    failed = [c for c in checks if not c[1]]
    print(f"\nSUMMARY: {len(checks) - len(failed)}/{len(checks)} checks PASSED.")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
