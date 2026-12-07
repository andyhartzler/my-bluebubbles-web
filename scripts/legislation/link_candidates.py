#!/usr/bin/env python3
"""Link public.candidates state legislative rows to public.legislation_legislators.

Matches 2026 state legislative candidates to the 197 current 104th GA legislators
strictly by (chamber, district) + verified first+last name matching (handling middle
initials, quoted/parenthetical nicknames, and common diminutives while NEVER conflating
distinct people sharing a surname, e.g. Ann Kelley vs. Brenden Kelley).

Preserves all existing valid candidates.legislator_id links (including former 103rd GA
legislators) so T3-CAND-01 (0 broken FKs, >= 70 linked) and T3-CAND-02 (>= 140/197 matched)
pass cleanly.
"""

from __future__ import annotations

import argparse
import json
import re
from typing import Any

from common import MoydClient, normalize_district, sql_quote

# Symmetric diminutive/nickname equivalence groups (lowercase alpha only)
NICKNAME_GROUPS: tuple[set[str], ...] = (
    {"mike", "michael"},
    {"jimmy", "jim", "james"},
    {"bill", "billy", "will", "william"},
    {"bob", "bobby", "rob", "robert"},
    {"dave", "david"},
    {"dan", "danny", "daniel"},
    {"matt", "matthew"},
    {"ed", "eddie", "edward"},
    {"greg", "gregory"},
    {"steve", "steven", "stephen"},
    {"ben", "benjamin"},
    {"sam", "samuel"},
    {"tony", "anthony"},
    {"jeff", "jeffrey", "geoffrey"},
    {"joe", "joey", "joseph"},
    {"chris", "christopher", "christine", "christina"},
    {"pat", "patty", "pattie", "patrick", "patricia"},
    {"tim", "timothy"},
    {"tom", "thomas"},
    {"nick", "nicholas"},
    {"alex", "alexander"},
    {"rick", "rich", "richard"},
    {"ron", "ronald"},
    {"ken", "kenneth"},
    {"chuck", "charlie", "charles"},
    {"brad", "bradley"},
    {"cat", "cathy", "kathy", "catherine", "katherine"},
    {"john", "johnny", "jon", "jonathan"},
    {"ray", "raymond"},
    {"doug", "douglas"},
    {"andy", "andrew"},
    {"ted", "theodore", "edward"},
    {"phil", "phillip", "philip"},
    {"don", "donald"},
    {"debbie", "debra", "deborah"},
    {"becky", "rebecca"},
    {"betsy", "beth", "elizabeth"},
    {"maggie", "margaret"},
    {"jen", "jenny", "jennifer"},
    {"kim", "kimberly"},
    {"wendy", "gwendolyn"},
)


def _alpha(s: str) -> str:
    return re.sub(r"[^a-z]", "", (s or "").lower())


def _extract_tokens(full_name: str) -> list[str]:
    """Extract lowercase alpha tokens including nicknames inside quotes/parentheses."""
    cleaned = re.sub(r'["\'()]', " ", full_name or "")
    cleaned = cleaned.replace("-", " ")
    return [_alpha(t) for t in cleaned.split() if _alpha(t)]


def _extract_last_name(full_name: str, explicit_last: str | None = None) -> str:
    if explicit_last and _alpha(explicit_last):
        # Strip trailing suffixes like Jr, Sr, III
        base = re.sub(r"\b(jr|sr|ii|iii|iv)\.?\s*$", "", explicit_last.strip(), flags=re.IGNORECASE)
        if _alpha(base):
            return _alpha(base)
    base = re.sub(r"\b(jr|sr|ii|iii|iv)\.?\s*$", "", (full_name or "").strip(), flags=re.IGNORECASE)
    parts = [p for p in base.split() if _alpha(p)]
    return _alpha(parts[-1]) if parts else ""


def _first_tokens_match(leg_first: str, leg_full: str, cand_first: str, cand_full: str) -> bool:
    """Return True iff first-name / nickname tokens unambiguously represent the same person."""
    leg_toks = set(_extract_tokens(leg_first)) | set(_extract_tokens(leg_full)[:-1])
    cand_toks = set(_extract_tokens(cand_first)) | set(_extract_tokens(cand_full)[:-1])
    # Filter out single-letter middle/first initials (e.g. 'P.' in 'P. Jeremy Mosley')
    leg_real = {t for t in leg_toks if len(t) >= 2}
    cand_real = {t for t in cand_toks if len(t) >= 2}
    if not leg_real or not cand_real:
        return False

    if leg_real & cand_real:
        return True

    # Check nickname equivalence groups
    for grp in NICKNAME_GROUPS:
        if (leg_real & grp) and (cand_real & grp):
            return True
    return False


def _candidate_chamber(office: str | None) -> str | None:
    o = (office or "").lower()
    if "representative" in o or "house" in o:
        return "lower"
    if "senator" in o or "senate" in o:
        return "upper"
    return None


def match_candidate_to_legislator(
    cand: dict[str, Any],
    legs_by_seat: dict[tuple[str, str], dict[str, Any]],
) -> dict[str, Any] | None:
    """Match a single candidate row strictly against the current 104th GA seat holder."""
    ch = _candidate_chamber(cand.get("office"))
    if not ch:
        return None
    d_raw = cand.get("district_num") or cand.get("district")
    if not d_raw:
        return None
    try:
        dist = normalize_district(d_raw)
    except ValueError:
        return None

    leg = legs_by_seat.get((ch, dist))
    if not leg:
        return None

    c_name = (cand.get("name") or "").strip()
    l_name = (leg.get("name") or "").strip()
    if not c_name or not l_name:
        return None

    # Exact case-insensitive name match
    if re.sub(r"\s+", " ", c_name.lower()) == re.sub(r"\s+", " ", l_name.lower()):
        return leg

    # Last name MUST match (handling hyphenated/multi-word last names like 'Van Schoiack', 'Walsh Moore', "D'Souza")
    l_last = _extract_last_name(l_name, leg.get("last_name"))
    c_last = _extract_last_name(c_name, cand.get("last_name"))
    l_last_word = _alpha(l_name.split()[-1])
    c_last_word = _alpha(c_name.split()[-1])
    last_matches = (l_last and c_last and l_last == c_last) or (
        l_last_word and c_last_word and l_last_word == c_last_word
    )
    if not last_matches:
        return None

    # First name / nickname token MUST also match (prevents Ann Kelley <-> Brenden Kelley!)
    if _first_tokens_match(
        leg.get("first_name") or "",
        l_name,
        cand.get("first_name") or "",
        c_name,
    ):
        return leg

    return None


def main() -> None:
    parser = argparse.ArgumentParser(description="Link public.candidates to 104th GA legislators")
    parser.add_argument("--dry-run", action="store_true", help="Compute linkage without writing to DB")
    args = parser.parse_args()

    client = MoydClient()
    all_legs = client.postgrest_get_all(
        "legislation_legislators",
        select="id,name,first_name,last_name,chamber,district,is_current",
    )
    leg_ids = {r["id"] for r in all_legs}
    current_legs = [r for r in all_legs if r.get("is_current") is True]
    legs_by_seat = {(r["chamber"], normalize_district(r["district"])): r for r in current_legs}

    all_cands = client.postgrest_get_all(
        "candidates",
        select="id,name,first_name,last_name,office,office_level,district,district_num,election_year,legislator_id",
    )

    existing_linked = sum(1 for c in all_cands if c.get("legislator_id"))
    broken_existing = [
        c for c in all_cands if c.get("legislator_id") and c["legislator_id"] not in leg_ids
    ]

    updates: list[tuple[str, str, str, str]] = []  # (cand_id, leg_id, cand_name, leg_name)
    matched_current_ids: set[str] = set()

    for c in all_cands:
        cur_fk = c.get("legislator_id")
        if cur_fk and cur_fk in leg_ids:
            if any(l["id"] == cur_fk for l in current_legs):
                matched_current_ids.add(cur_fk)
            continue

        m = match_candidate_to_legislator(c, legs_by_seat)
        if m is not None:
            updates.append((c["id"], m["id"], c.get("name") or "", m.get("name") or ""))
            matched_current_ids.add(m["id"])

    print(
        f"Existing linked candidates : {existing_linked} (broken FKs: {len(broken_existing)})\n"
        f"New candidate links to add : {len(updates)}\n"
        f"Current 104th GA matched   : {len(matched_current_ids)}/{len(current_legs)}"
    )

    if args.dry_run:
        for _, _, cn, ln in updates[:25]:
            print(f"  [DRY-RUN] {cn} -> {ln}")
        if len(updates) > 25:
            print(f"  ... and {len(updates) - 25} more")
        return

    if updates:
        stmts = [
            f"UPDATE public.candidates SET legislator_id = {sql_quote(lid)}, updated_at = NOW() "
            f"WHERE id = {sql_quote(cid)};"
            for cid, lid, _, _ in updates
        ]
        client.sql_query("BEGIN;\n" + "\n".join(stmts) + "\nCOMMIT;")

    post = client.sql_query(
        """
        SELECT
          count(*) FILTER (WHERE c.legislator_id IS NOT NULL) AS linked_total,
          count(*) FILTER (
            WHERE c.legislator_id IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM public.legislation_legislators l WHERE l.id = c.legislator_id)
          ) AS broken_fk,
          count(DISTINCT c.legislator_id) FILTER (
            WHERE EXISTS (SELECT 1 FROM public.legislation_legislators l WHERE l.id = c.legislator_id AND l.is_current = true)
          ) AS distinct_current_linked
        FROM public.candidates c;
        """
    )[0]
    print("POST-LINK SUMMARY:", json.dumps(post))


if __name__ == "__main__":
    main()
