#!/usr/bin/env python3
"""Reconcile public.legislation_legislators to the 104th Missouri General Assembly (2027).

Authoritative live sources:
  - MO House 271 XML feed: documents.house.mo.gov/xml/271-MemberList.xml & 271-{001..163}.xml
  - MO House 261 Committees XML: documents.house.mo.gov/xml/261-CommitteeList.xml
  - MO Senate site (IPv4): www.senate.mo.gov/Senators/Member?id={id} & PastSenators?id={id}
  - OpenStates people repo (git sparse checkout, zero API calls): data/mo/{legislature,retired}
  - Internal MoYD public.candidates (read-only fallback for freshman biographies)

Mutation safety guarantees:
  - NEVER deletes any legislation_legislators row (preserves all 2026 sponsor & candidate FKs).
  - Marks departing 103rd GA rows is_current=false BEFORE inserting incoming freshmen.
  - Promotes the 6 House->Senate movers IN-PLACE on their existing UUIDs (preserving
    openstates_person_id, voter-file DOBs, linked_member_id, sponsor counts, and photos).
  - Updates returning incumbents IN-PLACE, matching House strictly by full name (+ explicit
    Dist 140 Jamie Gragg -> Jamie Ray Gragg) so Dist 127 Ann Kelley != Brenden Kelley.
  - Fully idempotent: safe to re-run without duplicates or unique constraint collisions.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import html as html_lib
import json
import re
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any

from common import (
    MoydClient,
    clean_bio,
    clean_house_address,
    extract_house_room,
    fetch_url,
    normalize_district,
    normalize_party,
    sql_jsonb,
    sql_quote,
)

HOUSE_MEMBER_LIST_URL = "https://documents.house.mo.gov/xml/271-MemberList.xml"
HOUSE_COMMITTEE_LIST_URL = "https://documents.house.mo.gov/xml/261-CommitteeList.xml"
SENATE_BASE_URL = "https://www.senate.mo.gov"
OPENSTATES_PEOPLE_REPO = "https://github.com/openstates/people.git"

# Verified 103rd GA -> 104th GA OpenStates ID backfills (Explorer 3 §1.3)
OPENSTATES_ID_BACKFILLS: dict[str, str] = {
    "f3954535-1886-4274-b1c5-74ba715af991": "ocd-person/6f65a218-7bef-4fa3-b86c-907ed92296d8",  # Yolonda Fountain Henderson (HD 85)
    "5942d5c2-349d-4ced-ab15-ac93de03f484": "ocd-person/f3250139-5c42-40d9-b535-2e7137f83f1e",  # Dean Van Schoiack (HD 9)
    "93cb3162-cfcd-4dcb-ad4f-9a981c9c6170": "ocd-person/3d236739-37ea-4cdb-8f3b-513b12a47d16",  # Justin Sparks (former HD 110)
}

# Known DB party bug on outgoing SD 14 Senator Brian Williams (Explorer 1 §3.1, Explorer 3 §1.2)
BRIAN_WILLIAMS_ID = "de0fae1a-6680-44fe-a501-8eaf49a9e5a7"

# Explicit returning House name spelling updates (Explorer 2 §1.1)
HOUSE_NAME_ALIASES: dict[tuple[str, str], str] = {
    ("140", "jamie ray gragg"): "jamie gragg",
}

# Verified 104th GA Senate 34-member blueprint (Explorer 3 §1.4)
# kind: 'holdover' (odd 2025-2029), 'reelected' (even 2027-2031),
#       'mover' (House -> Senate in-place 2027-2031), 'new' (non-House 2027-2031)
SENATE_104TH: list[dict[str, Any]] = [
    {"district": "1", "name": "Doug Beck", "first_name": "Doug", "last_name": "Beck", "party": "Democratic", "kind": "holdover", "senate_id": 3, "phone": "573-751-0220", "email": "doug.beck@senate.mo.gov"},
    {"district": "2", "name": "Nick Schroer", "first_name": "Nick", "last_name": "Schroer", "party": "Republican", "kind": "reelected", "senate_id": 276, "phone": "573-751-1282", "email": "nick.schroer@senate.mo.gov"},
    {"district": "3", "name": "Mike Henderson", "first_name": "Mike", "last_name": "Henderson", "party": "Republican", "kind": "holdover", "senate_id": 6368, "phone": "573-751-4008", "email": "mike.henderson@senate.mo.gov"},
    {"district": "4", "name": "Gina Mitten", "first_name": "Gina", "last_name": "Mitten", "party": "Democratic", "kind": "new", "senate_id": 6726, "phone": "573-751-3599", "email": "gina.mitten@senate.mo.gov", "openstates_person_id": "ocd-person/3f529d4b-d116-43c5-9126-f78cf8f065d2"},
    {"district": "5", "name": "Steven Roberts", "first_name": "Steven", "last_name": "Roberts", "party": "Democratic", "kind": "holdover", "senate_id": 26, "phone": "573-751-4415", "email": "steven.roberts@senate.mo.gov"},
    {"district": "6", "name": "Jake Vogel", "first_name": "Jake", "last_name": "Vogel", "party": "Republican", "kind": "new", "senate_id": 6727, "phone": "573-751-2076", "email": "jake.vogel@senate.mo.gov"},
    {"district": "7", "name": "Patty Lewis", "first_name": "Patty", "last_name": "Lewis", "party": "Democratic", "kind": "holdover", "senate_id": 6369, "phone": "573-751-6607", "email": "patty.lewis@senate.mo.gov"},
    {"district": "8", "name": "Keri Ingle", "first_name": "Keri", "last_name": "Ingle", "party": "Democratic", "kind": "mover", "senate_id": 6728, "phone": "573-751-1464", "email": "keri.ingle@senate.mo.gov", "existing_id": "895c531f-00dc-414f-b4fe-bedb5c5b9910", "former_house_district": "35"},
    {"district": "9", "name": "Barbara Washington", "first_name": "Barbara", "last_name": "Washington", "party": "Democratic", "kind": "holdover", "senate_id": 31, "phone": "573-751-3158", "email": "barbara.washington@senate.mo.gov"},
    {"district": "10", "name": "Mike Deering", "first_name": "Mike", "last_name": "Deering", "party": "Republican", "kind": "new", "senate_id": 6729, "phone": "573-751-2757", "email": "mike.deering@senate.mo.gov"},
    {"district": "11", "name": "Joe Nicola", "first_name": "Joe", "last_name": "Nicola", "party": "Republican", "kind": "holdover", "senate_id": 6370, "phone": "573-751-3074", "email": "joe.nicola@senate.mo.gov"},
    {"district": "12", "name": "Rusty Black", "first_name": "Rusty", "last_name": "Black", "party": "Republican", "kind": "reelected", "senate_id": 270, "phone": "573-751-1415", "email": "rusty.black@senate.mo.gov"},
    {"district": "13", "name": "Angela Mosley", "first_name": "Angela", "last_name": "Mosley", "party": "Democratic", "kind": "holdover", "senate_id": 20, "phone": "573-751-2420", "email": "angela.mosley@senate.mo.gov"},
    {"district": "14", "name": "Raychel Proudie", "first_name": "Raychel", "last_name": "Proudie", "party": "Democratic", "kind": "mover", "senate_id": 6730, "phone": "573-751-4106", "email": "raychel.proudie@senate.mo.gov", "existing_id": "affc9962-e72e-4fb2-8912-85513e84cd34", "former_house_district": "73"},
    {"district": "15", "name": "David Gregory", "first_name": "David", "last_name": "Gregory", "party": "Republican", "kind": "holdover", "senate_id": 6371, "phone": "573-751-5568", "email": "david.gregory@senate.mo.gov"},
    {"district": "16", "name": "Bill Hardwick", "first_name": "Bill", "last_name": "Hardwick", "party": "Republican", "kind": "mover", "senate_id": 6731, "phone": "573-751-5713", "email": "bill.hardwick@senate.mo.gov", "existing_id": "3530bf4e-b173-48d3-bb41-488f9aa54aa6", "former_house_district": "121"},
    {"district": "17", "name": "Maggie Nurrenbern", "first_name": "Maggie", "last_name": "Nurrenbern", "party": "Democratic", "kind": "holdover", "senate_id": 6372, "phone": "573-751-5282", "email": "maggie.nurrenbern@senate.mo.gov"},
    {"district": "18", "name": "Greg Sharpe", "first_name": "Greg", "last_name": "Sharpe", "party": "Republican", "kind": "mover", "senate_id": 6732, "phone": "573-751-7985", "email": "greg.sharpe@senate.mo.gov", "existing_id": "3865cadd-2d44-4cf2-8bff-de3e018904e0", "former_house_district": "4"},
    {"district": "19", "name": "Stephen Webber", "first_name": "Stephen", "last_name": "Webber", "party": "Democratic", "kind": "holdover", "senate_id": 6373, "phone": "573-751-3931", "email": "stephen.webber@senate.mo.gov"},
    {"district": "20", "name": "Lori Rook", "first_name": "Lori", "last_name": "Rook", "party": "Republican", "kind": "new", "senate_id": 6733, "phone": "573-751-1503", "email": "lori.rook@senate.mo.gov"},
    {"district": "21", "name": "Kurtis Gregory", "first_name": "Kurtis", "last_name": "Gregory", "party": "Republican", "kind": "holdover", "senate_id": 6374, "phone": "573-751-4302", "email": "kurtis.gregory@senate.mo.gov"},
    {"district": "22", "name": "Jim Avery", "first_name": "Jim", "last_name": "Avery", "party": "Republican", "kind": "new", "senate_id": 6736, "phone": "573-751-1492", "email": "jim.avery@senate.mo.gov"},
    {"district": "23", "name": "Adam Schnelting", "first_name": "Adam", "last_name": "Schnelting", "party": "Republican", "kind": "holdover", "senate_id": 6375, "phone": "573-751-1141", "email": "adam.schnelting@senate.mo.gov"},
    {"district": "24", "name": "Tracy McCreery", "first_name": "Tracy", "last_name": "McCreery", "party": "Democratic", "kind": "reelected", "senate_id": 277, "phone": "573-751-9762", "email": "tracy.mccreery@senate.mo.gov"},
    {"district": "25", "name": "Jason Bean", "first_name": "Jason", "last_name": "Bean", "party": "Republican", "kind": "holdover", "senate_id": 2, "phone": "573-751-4843", "email": "jason.bean@senate.mo.gov"},
    {"district": "26", "name": "Ben Brown", "first_name": "Ben", "last_name": "Brown", "party": "Republican", "kind": "reelected", "senate_id": 271, "phone": "573-751-3678", "email": "ben.brown@senate.mo.gov"},
    {"district": "27", "name": "Jamie Burger", "first_name": "Jamie", "last_name": "Burger", "party": "Republican", "kind": "holdover", "senate_id": 6376, "phone": "573-751-2459", "email": "jamie.burger@senate.mo.gov"},
    {"district": "28", "name": "Sam Alexander", "first_name": "Sam", "last_name": "Alexander", "party": "Republican", "kind": "new", "senate_id": 6737, "phone": "573-751-8793", "email": "sam.alexander@senate.mo.gov"},
    {"district": "29", "name": "Mike Moon", "first_name": "Mike", "last_name": "Moon", "party": "Republican", "kind": "holdover", "senate_id": 19, "phone": "573-751-1480", "email": "mike.moon@senate.mo.gov"},
    {"district": "30", "name": "Betsy Fogle", "first_name": "Betsy", "last_name": "Fogle", "party": "Democratic", "kind": "mover", "senate_id": 6738, "phone": "573-751-1311", "email": "betsy.fogle@senate.mo.gov", "existing_id": "755a1381-554e-46e9-a1f2-2d7c59c81ab0", "former_house_district": "135"},
    {"district": "31", "name": "Rick Brattin", "first_name": "Rick", "last_name": "Brattin", "party": "Republican", "kind": "holdover", "senate_id": 5, "phone": "573-751-2108", "email": "rick.brattin@senate.mo.gov"},
    {"district": "32", "name": "Jill Carter", "first_name": "Jill", "last_name": "Carter", "party": "Republican", "kind": "reelected", "senate_id": 273, "phone": "573-751-2173", "email": "jill.carter@senate.mo.gov"},
    {"district": "33", "name": "Brad Hudson", "first_name": "Brad", "last_name": "Hudson", "party": "Republican", "kind": "holdover", "senate_id": 6377, "phone": "573-751-1882", "email": "brad.hudson@senate.mo.gov"},
    {"district": "34", "name": "Mike Jones", "first_name": "Mike", "last_name": "Jones", "party": "Republican", "kind": "mover", "senate_id": 6739, "phone": "573-751-2183", "email": "mike.jones@senate.mo.gov", "existing_id": "21eb404d-107d-4d5b-a9ac-459504a7c8bc", "former_house_district": "12"},
]

DEPARTING_SENATE_IDS: set[str] = {
    "3441a83b-f761-4ac1-84ac-e964fc321515",  # Karla May (SD 4)
    "7212f517-6c0f-43aa-80fe-71f439989108",  # Mike Bernskoetter (SD 6)
    "1d7c93a7-51b4-4181-9ddc-29bc1d7d8e38",  # Mike Cierpiot (SD 8)
    "f1008551-6c69-4883-8a65-83a2c3829c4e",  # Travis Fitzwater (SD 10)
    "de0fae1a-6680-44fe-a501-8eaf49a9e5a7",  # Brian Williams (SD 14)
    "15794e2a-0052-4c04-814a-e409fdc956e6",  # Justin Brown (SD 16)
    "c5454c07-b10f-49d8-9566-99d9f0e39205",  # Cindy O'Laughlin (SD 18)
    "3846b9e6-f8fd-4e7e-b1a5-9277c20b8d42",  # Curtis Trent (SD 20)
    "8103d39a-47c6-4d5d-8137-c3da1cf0b1d7",  # Mary Elizabeth Coleman (SD 22)
    "a7068ce3-a48c-4676-b692-be44447933f0",  # Sandy Crawford (SD 28)
    "13d80010-9340-4ecd-894c-0e4eda437793",  # Lincoln Hough (SD 30)
    "e5e75611-740d-401f-867c-b5cc7fb87704",  # Tony Luetkemeyer (SD 34)
}

# Verified 104th GA House Leadership (14 leaders: 7 R + 7 D; Explorer 2 §1.7)
HOUSE_LEADERSHIP_104TH: dict[str, str] = {
    "134": "Speaker of the House",             # Alex Riley (R)
    "40": "Speaker Pro Tem",                   # Chad Perkins (R)
    "137": "Majority Floor Leader",            # Darin Chappell (R)
    "49": "Assistant Majority Floor Leader",   # Jim Schulte (R)
    "58": "Majority Caucus Whip",              # Willard Haley (R)
    "143": "Majority Caucus Chair",            # Bennie Cook (R)
    "33": "Majority Caucus Secretary",         # Carolyn Caton (R)
    "14": "Minority Floor Leader",             # Ashley Aune (D)
    "76": "Assistant Minority Floor Leader",   # Marlon Anderson (D)
    "90": "Minority Whip",                     # Mark Boyko (D)
    "18": "Minority Caucus Chair",             # Eric Woods (D)
    "70": "Minority Caucus Vice Chair",        # Stephanie Boykin (D)
    "25": "Minority Caucus Secretary",         # Pattie Mansur (D)
    "93": "Minority Caucus Policy Chair",      # Bridget Walsh Moore (D)
}

# Verified 104th GA Senate Leadership (8 leaders: 6 R + 2 D; Explorer 3 §1.6)
SENATE_LEADERSHIP_104TH: dict[str, str] = {
    "25": "President Pro Tem",                 # Jason Bean (R)
    "2": "Majority Floor Leader",              # Nick Schroer (R)
    "32": "Assistant Majority Floor Leader",   # Jill Carter (R)
    "11": "Majority Caucus Chair",             # Joe Nicola (R)
    "26": "Majority Caucus Secretary",         # Ben Brown (R)
    "6": "Majority Caucus Whip",               # Jake Vogel (R)
    "19": "Minority Floor Leader",             # Stephen Webber (D)
    "13": "Minority Caucus Chair",             # Angela Mosley (D)
}


def _norm_key(name: str) -> str:
    return re.sub(r"\s+", " ", (name or "").strip().lower())


def fetch_house_271_members() -> list[dict[str, Any]]:
    """Fetch 271-MemberList.xml and all 163 271-{001..163}.xml files (max_workers=4)."""
    status, _, body = fetch_url(HOUSE_MEMBER_LIST_URL, timeout=30, retries=4)
    if status != 200:
        raise RuntimeError(f"Failed fetching {HOUSE_MEMBER_LIST_URL}: HTTP {status}")
    root = ET.fromstring(body)
    links: list[tuple[str, str]] = []
    for elem in root.findall(".//RepresentativeXML"):
        dist_raw = (elem.findtext("RepresentativeDistrict") or "").strip()
        link = (elem.findtext("RepresentativeXMLLink") or "").strip()
        if dist_raw and link:
            links.append((normalize_district(dist_raw), link))
    if len(links) != 163:
        raise RuntimeError(f"Expected 163 House districts in 271-MemberList.xml, got {len(links)}")

    def _fetch_one(item: tuple[str, str]) -> dict[str, Any]:
        dist, url = item
        st, _, xml_bytes = fetch_url(url, timeout=30, retries=5)
        if st != 200:
            raise RuntimeError(f"House XML dist {dist} HTTP {st}: {url}")
        mroot = ET.fromstring(xml_bytes)
        info = mroot.find(".//RepresentativeInfo")
        if info is None:
            raise RuntimeError(f"Missing RepresentativeInfo in {url}")

        def _tx(tag: str) -> str:
            return (info.findtext(tag) or "").strip()

        first = _tx("FirstName")
        last = _tx("LastName")
        full_name = f"{first} {last}".strip()
        d_norm = normalize_district(_tx("DistrictNum") or dist)
        party = normalize_party(_tx("Party"))
        raw_addr = _tx("CapitolAddress")
        room = extract_house_room(raw_addr)
        addr = clean_house_address(raw_addr)
        hometown = _tx("Hometown")
        counties = [
            (c.text or "").strip()
            for c in info.findall(".//Counties/County/CountyName")
            if (c.text or "").strip()
        ]
        year_elected_raw = _tx("YearElected")
        years_served_raw = _tx("YearsServed")
        year_elected = int(year_elected_raw) if year_elected_raw.isdigit() else None
        years_served = int(years_served_raw) if years_served_raw.isdigit() else 0
        leg_asst = _tx("LegislativeAssistant") or None
        photo_link = _tx("PhotoLink") or None
        raw_bio = info.findtext("Biography")
        bio = clean_bio(raw_bio)

        return {
            "district": d_norm,
            "first_name": first,
            "last_name": last,
            "name": full_name,
            "party": party,
            "capitol_email": _tx("EmailAddress"),
            "capitol_phone": _tx("PhoneNumber"),
            "capitol_address": addr,
            "room": room,
            "hometown": hometown,
            "counties": counties,
            "first_elected_year": year_elected,
            "years_served": years_served,
            "legislative_assistant": leg_asst,
            "photo_link": photo_link,
            "biography": bio,
            "legislature_url": f"https://house.mo.gov/MemberDetails.aspx?year=2027&code=R&district={int(d_norm):03d}",
        }

    members: list[dict[str, Any]] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        for rec in pool.map(_fetch_one, links):
            members.append(rec)

    members.sort(key=lambda r: int(r["district"]))
    if len(members) != 163:
        raise RuntimeError(f"Expected 163 parsed House members, got {len(members)}")
    return members


def fetch_house_261_committees() -> tuple[dict[tuple[str, str], list[dict[str, Any]]], dict[str, list[dict[str, Any]]]]:
    """Fetch 261-CommitteeList.xml and return:
      - house_by_name_dist[(norm_name, dist)] -> list of committee dicts
      - senate_by_last_dist[(norm_name)] -> list of joint/statutory committee dicts
    """
    status, _, body = fetch_url(HOUSE_COMMITTEE_LIST_URL, timeout=30, retries=4)
    if status != 200:
        raise RuntimeError(f"Failed fetching {HOUSE_COMMITTEE_LIST_URL}: HTTP {status}")
    root = ET.fromstring(body)

    house_map: dict[tuple[str, str], list[dict[str, Any]]] = {}
    senate_map: dict[str, list[dict[str, Any]]] = {}

    for comm in root.findall(".//Committee"):
        cid = (comm.findtext("ID") or "").strip()
        ctype = (comm.findtext("Type") or "").strip()
        cname = (comm.findtext("Name") or "").strip()
        if not cname:
            continue
        url = (
            f"https://house.mo.gov/Committees.aspx?category=all&committee={cid}&year=2026&code=R"
            if cid
            else None
        )
        member_elems = comm.findall(".//CommitteeMembers/CommitteeMember")
        chambers_present = {(m.findtext("Chamber") or "").strip().upper() for m in member_elems}
        is_joint = ("H" in chambers_present and "S" in chambers_present) or ctype.lower() == "statutory"

        for m in member_elems:
            mname = (m.findtext("MemberName") or "").strip()
            mdist_raw = (m.findtext("MemberDistrict") or "").strip()
            pos = (m.findtext("PositionName") or "Member").strip() or "Member"
            mch = (m.findtext("Chamber") or "").strip().upper()
            if mch not in ("H", "S") or not mname or not mdist_raw:
                continue
            try:
                mdist = normalize_district(mdist_raw)
            except ValueError:
                continue
            entry: dict[str, Any] = {
                "name": cname,
                "role": pos,
                "chamber": "joint" if is_joint else ("lower" if mch == "H" else "upper"),
                "session": "2026",
            }
            if url:
                entry["url"] = url

            if mch == "H":
                house_map.setdefault((_norm_key(mname), mdist), []).append(entry)
            elif mch == "S":
                senate_map.setdefault(_norm_key(mname), []).append(entry)

    return house_map, senate_map


def parse_senate_member_page(senate_id: int) -> dict[str, Any]:
    """Fetch and parse https://www.senate.mo.gov/Senators/Member?id={id} over IPv4."""
    url = f"{SENATE_BASE_URL}/Senators/Member?id={senate_id}"
    st, _, body = fetch_url(url, force_ipv4=True, timeout=25, retries=4)
    if st != 200:
        raise RuntimeError(f"Senate Member?id={senate_id} HTTP {st}")
    page = body.decode("utf-8", errors="replace")

    # Portrait URL
    m_img = re.search(r'(https?://www\.senate\.mo\.gov)?/(WebPhotos/SenatorPortraits/[^"\'\s<>]+)', page)
    portrait_url = f"{SENATE_BASE_URL}/{m_img.group(2)}" if m_img else None

    # Contact address, room, phone
    m_room = re.search(r"201\s+W\.?\s*Capitol\s+Ave\.?,?\s*Rm\.?\s*([0-9A-Za-z-]+)", page, re.IGNORECASE)
    room = m_room.group(1).strip() if m_room else None
    m_phone = re.search(r"(573-\d{3}-\d{4})", page)
    phone = m_phone.group(1).strip() if m_phone else None
    capitol_address = (
        f"201 W. Capitol Ave., Rm. {room}, Jefferson City, MO 65101"
        if room
        else "201 W. Capitol Ave., Jefferson City, MO 65101"
    )

    # Detail grid
    grid: dict[str, str] = {}
    for lbl, val in re.findall(
        r'detail-grid__label[^>]*>(.*?)</[^>]+>\s*<[^>]*detail-grid__value[^>]*>(.*?)</[^>]+>',
        page,
        re.DOTALL,
    ):
        k = html_lib.unescape(re.sub(r"<[^>]+>", " ", lbl)).strip().lower()
        v = re.sub(r"\s+", " ", html_lib.unescape(re.sub(r"<[^>]+>", " ", val))).strip()
        if k and v:
            grid[k] = v

    first_elected_year: int | None = None
    fe_raw = grid.get("first elected", "")
    m_yr = re.search(r"(19\d{2}|20\d{2})", fe_raw)
    if m_yr:
        first_elected_year = int(m_yr.group(1))

    # Counties from notes-content (skip "Contact Information")
    counties_text: str | None = None
    for nc in re.findall(r'class="notes-content"[^>]*>(.*?)</div>', page, re.DOTALL):
        txt = re.sub(r"\s+", " ", html_lib.unescape(re.sub(r"<[^>]+>", " ", nc))).strip()
        if txt and txt.lower() != "contact information":
            counties_text = txt
            break

    # Committees
    committees: list[dict[str, Any]] = []
    seen_comm: set[str] = set()
    for href, label in re.findall(
        r'<a[^>]*href="([^"]*CommitteeDetail[^"]*)"[^>]*>(.*?)</a>', page, re.DOTALL | re.IGNORECASE
    ):
        clean_href = html_lib.unescape(href).strip()
        clean_label = re.sub(r"\s+", " ", html_lib.unescape(re.sub(r"<[^>]+>", " ", label))).strip()
        if not clean_label:
            continue
        role = "Member"
        cname = clean_label
        m_role = re.match(
            r"^(.*?),\s*(Chair|Vice-?Chair|Ranking Minority Member|Ex-Officio Member|Member)$",
            clean_label,
            re.IGNORECASE,
        )
        if m_role:
            cname = m_role.group(1).strip()
            role = m_role.group(2).strip()
        if cname.lower() in seen_comm:
            continue
        seen_comm.add(cname.lower())
        committees.append(
            {
                "name": cname,
                "role": role,
                "chamber": "upper",
                "url": clean_href,
                "session": "2026",
            }
        )

    # Biography directly after </details></div>
    bio: str | None = None
    m_bio = re.search(
        r'</details>\s*</div>\s*<span[^>]*aria-live="polite"[^>]*>(.*?)</span>',
        page,
        re.DOTALL,
    )
    if m_bio:
        raw_html = m_bio.group(1)
        raw_html = re.sub(r"<table.*?</table>", "", raw_html, flags=re.DOTALL | re.IGNORECASE)
        raw_html = re.sub(r"<br\s*/?>", "\n", raw_html, flags=re.IGNORECASE)
        raw_html = re.sub(r"</p>", "\n\n", raw_html, flags=re.IGNORECASE)
        raw_text = html_lib.unescape(re.sub(r"<[^>]+>", "", raw_html))
        bio = clean_bio(raw_text)

    return {
        "legislature_url": url,
        "portrait_url": portrait_url,
        "room": room,
        "phone": phone,
        "capitol_address": capitol_address,
        "first_elected_year": first_elected_year,
        "counties_text": counties_text,
        "legislative_staff": grid.get("legislative staff"),
        "district_staff": grid.get("district staff"),
        "committees": committees,
        "biography": bio,
    }


def parse_senate_past_page(senate_id: int) -> dict[str, Any]:
    """Fetch and parse https://www.senate.mo.gov/Senators/PastSenators?id={id} over IPv4."""
    url = f"{SENATE_BASE_URL}/Senators/PastSenators?id={senate_id}"
    st, _, body = fetch_url(url, force_ipv4=True, timeout=25, retries=4)
    if st != 200:
        raise RuntimeError(f"Senate PastSenators?id={senate_id} HTTP {st}")
    page = body.decode("utf-8", errors="replace")

    counties_text: str | None = None
    m_dist = re.search(r"District\s+\d+\s*[-–—]\s*([^<]+)", page, re.IGNORECASE)
    if m_dist:
        counties_text = re.sub(r"\s+", " ", html_lib.unescape(m_dist.group(1))).strip()

    years_of_service: str | None = None
    m_yos = re.search(r"Years of Service:\s*([0-9-]+)", page, re.IGNORECASE)
    if m_yos:
        years_of_service = m_yos.group(1).strip()

    return {
        "legislature_url": url,
        "counties_text": counties_text,
        "years_of_service": years_of_service,
    }


def _parse_openstates_yaml_simple(text: str) -> dict[str, Any]:
    """Pure-stdlib parser for relevant top-level/nested fields in openstates/people MO YAMLs."""
    data: dict[str, Any] = {"offices": []}
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        if line.startswith("id:"):
            data["id"] = line.split(":", 1)[1].strip().strip("'\"")
        elif line.startswith("name:"):
            data["name"] = line.split(":", 1)[1].strip().strip("'\"")
        elif line.startswith("email:"):
            data["email"] = line.split(":", 1)[1].strip().strip("'\"")
        elif line.startswith("extras:"):
            i += 1
            while i < len(lines) and (lines[i].startswith("  ") or not lines[i].strip()):
                sub = lines[i].strip()
                if sub.startswith("hometown:"):
                    data["hometown"] = sub.split(":", 1)[1].strip().strip("'\"")
                i += 1
            continue
        elif line.startswith("offices:"):
            i += 1
            cur: dict[str, str] | None = None
            while i < len(lines) and (lines[i].startswith("  ") or lines[i].startswith("- ") or not lines[i].strip()):
                raw = lines[i]
                stripped = raw.strip()
                if not stripped:
                    i += 1
                    continue
                if raw.startswith("- ") or stripped.startswith("- "):
                    if cur:
                        data["offices"].append(cur)
                    cur = {}
                    after = stripped[2:].strip()
                    if ":" in after:
                        k, v = after.split(":", 1)
                        cur[k.strip()] = v.strip().strip("'\"")
                elif cur is not None and ":" in stripped:
                    k, v = stripped.split(":", 1)
                    cur[k.strip()] = v.strip().strip("'\"")
                i += 1
            if cur:
                data["offices"].append(cur)
            continue
        i += 1
    return data


def load_openstates_people_mo() -> dict[str, dict[str, Any]]:
    """Sparse-checkout openstates/people data/mo into temp dir (cleaned up in finally).

    Returns dict keyed by openstates_person_id AND normalized lowercase name.
    Zero OpenStates API quota used.
    """
    by_key: dict[str, dict[str, Any]] = {}
    with tempfile.TemporaryDirectory(prefix="m3a_os_people_") as tmpdir:
        subprocess.run(
            [
                "git",
                "clone",
                "--depth=1",
                "--filter=blob:none",
                "--sparse",
                OPENSTATES_PEOPLE_REPO,
                tmpdir,
            ],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=90,
        )
        subprocess.run(
            ["git", "-C", tmpdir, "sparse-checkout", "set", "data/mo/legislature", "data/mo/retired"],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=60,
        )
        for sub in ("data/mo/legislature", "data/mo/retired"):
            folder = Path(tmpdir) / sub
            if not folder.exists():
                continue
            for yml_path in folder.glob("*.yml"):
                parsed = _parse_openstates_yaml_simple(yml_path.read_text(encoding="utf-8", errors="replace"))
                oid = parsed.get("id")
                name = parsed.get("name")
                if oid:
                    by_key[oid] = parsed
                if name and _norm_key(name) not in by_key:
                    by_key[_norm_key(name)] = parsed
    return by_key


def parse_counties_list(counties_text: str | None) -> list[str]:
    """Turn Senate 'Counties' prose into a clean list while preserving original prose too."""
    if not counties_text:
        return []
    parts = re.split(r",\s+and\s+|,\s*|\s+and\s+", counties_text)
    return [p.strip().rstrip(".") for p in parts if p.strip()]


def load_candidate_bios(client: MoydClient) -> dict[tuple[str, str], list[dict[str, Any]]]:
    """Load state-legislative candidate rows grouped by (chamber, district) for clean bio fallback."""
    rows = client.postgrest_get_all(
        "candidates",
        select="id,name,first_name,last_name,office,district,district_num,bio",
        params={"election_year": "eq.2026"},
    )
    by_seat: dict[tuple[str, str], list[dict[str, Any]]] = {}
    for r in rows:
        office = (r.get("office") or "").lower()
        if "representative" in office or "house" in office:
            ch = "lower"
        elif "senator" in office or "senate" in office:
            ch = "upper"
        else:
            continue
        d_raw = r.get("district_num") or r.get("district")
        if not d_raw:
            continue
        try:
            d = normalize_district(d_raw)
        except ValueError:
            continue
        by_seat.setdefault((ch, d), []).append(r)
    return by_seat


def find_candidate_bio(
    cand_by_seat: dict[tuple[str, str], list[dict[str, Any]]],
    chamber: str,
    district: str,
    first_name: str,
    last_name: str,
) -> str | None:
    """Return a clean candidate bio (>= 80 chars, non-placeholder) if exact/strong name matches."""
    cands = cand_by_seat.get((chamber, district), [])
    target_last = re.sub(r"[^a-z]", "", last_name.lower())
    target_first = re.sub(r"[^a-z]", "", first_name.split()[0].lower()) if first_name else ""
    for c in cands:
        bio = clean_bio(c.get("bio"))
        if not bio or len(bio) < 80:
            continue
        cname = _norm_key(c.get("name") or "")
        clast = re.sub(r"[^a-z]", "", (c.get("last_name") or cname.split()[-1] if cname else "").lower())
        if target_last and clast == target_last:
            # Confirm first name token (or nickname in name) matches to avoid same-surname conflation
            if target_first and (
                target_first in re.sub(r"[^a-z]", "", cname)
                or (target_first == "jimmy" and "james" in cname)
                or (target_first == "mike" and "michael" in cname)
                or (target_first == "cat" and "cathy" in cname)
            ):
                return bio
    return None


def main() -> None:
    parser = argparse.ArgumentParser(description="Reconcile 104th GA MO Legislator Roster")
    parser.add_argument("--dry-run", action="store_true", help="Compute plan without writing to DB")
    args = parser.parse_args()

    client = MoydClient()
    print("[1/6] Fetching authoritative MO House 271 XML (163 districts) & 261 CommitteeList...")
    house_271 = fetch_house_271_members()
    house_261_comms, senate_261_comms = fetch_house_261_committees()
    print(f"      Fetched {len(house_271)} House members, {len(house_261_comms)} House committee-member keys, {len(senate_261_comms)} Senate joint-committee keys.")

    print("[2/6] Fetching MO Senate live pages over IPv4 (22 Member + 12 PastSenators)...")
    senate_live: dict[str, dict[str, Any]] = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        futs = {}
        for s in SENATE_104TH:
            fn = parse_senate_member_page if s["kind"] in ("holdover", "reelected") else parse_senate_past_page
            futs[pool.submit(fn, s["senate_id"])] = s["district"]
        for fut in concurrent.futures.as_completed(futs):
            dist = futs[fut]
            senate_live[dist] = fut.result()
    print(f"      Fetched live senate.mo.gov pages for {len(senate_live)}/34 Senators.")

    print("[3/6] Loading openstates/people Missouri YAML metadata (zero OpenStates API calls)...")
    os_people = load_openstates_people_mo()
    print(f"      Loaded {len(os_people)} OpenStates lookup keys.")

    print("[4/6] Reading live public.legislation_legislators and public.candidates...")
    db_rows = client.postgrest_get_all("legislation_legislators", select="*")
    cand_by_seat = load_candidate_bios(client)
    print(f"      Existing legislation_legislators rows: {len(db_rows)}")

    by_id: dict[str, dict[str, Any]] = {r["id"]: r for r in db_rows}
    # Index existing rows for matching
    lower_by_name: dict[str, list[dict[str, Any]]] = {}
    upper_by_name: dict[str, list[dict[str, Any]]] = {}
    for r in db_rows:
        nk = _norm_key(r.get("name") or "")
        if r.get("chamber") == "lower":
            lower_by_name.setdefault(nk, []).append(r)
        elif r.get("chamber") == "upper":
            upper_by_name.setdefault(nk, []).append(r)

    mover_ids = {s["existing_id"] for s in SENATE_104TH if s["kind"] == "mover"}

    # Match each of the 163 House 271 members against existing DB rows (strict full name match)
    house_returning_matches: list[tuple[dict[str, Any], dict[str, Any]]] = []  # (db_row, xml_rec)
    house_new_inserts: list[dict[str, Any]] = []
    matched_lower_ids: set[str] = set()

    for rec in house_271:
        nk = _norm_key(rec["name"])
        alias = HOUSE_NAME_ALIASES.get((rec["district"], nk))
        candidates_db = lower_by_name.get(nk, [])
        if not candidates_db and alias:
            candidates_db = lower_by_name.get(alias, [])

        # Exclude any row that is a House->Senate mover
        candidates_db = [r for r in candidates_db if r["id"] not in mover_ids]
        # Prefer same district match if multiple rows somehow share name
        match = None
        for r in candidates_db:
            if normalize_district(r["district"]) == rec["district"]:
                match = r
                break
        if match is None and len(candidates_db) == 1:
            match = candidates_db[0]

        if match is not None:
            house_returning_matches.append((match, rec))
            matched_lower_ids.add(match["id"])
        else:
            house_new_inserts.append(rec)

    # Identify departing House incumbents: existing lower rows currently is_current=true that are NOT returning and NOT movers
    departing_house_ids = {
        r["id"]
        for r in db_rows
        if r.get("chamber") == "lower"
        and r.get("is_current") is True
        and r["id"] not in matched_lower_ids
        and r["id"] not in mover_ids
    }

    # Verify Dist 127 Ann Kelley & Dist 2 Mazzie Christensen are in departing_house_ids (or already is_current=false)
    for must_depart_name in ("ann kelley", "mazzie christensen"):
        rows_for_name = lower_by_name.get(must_depart_name, [])
        for r in rows_for_name:
            if r["id"] in matched_lower_ids:
                raise RuntimeError(f"SAFETY ABORT: {r['name']} must NOT be matched as returning!")

    # Match 22 returning Senators + 6 movers + 6 newcomers (handling idempotent re-runs too!)
    senate_returning_matches: list[tuple[dict[str, Any], dict[str, Any]]] = []
    senate_mover_matches: list[tuple[dict[str, Any], dict[str, Any]]] = []
    senate_new_inserts: list[dict[str, Any]] = []

    for s in SENATE_104TH:
        if s["kind"] == "mover":
            db_r = by_id.get(s["existing_id"])
            if not db_r:
                raise RuntimeError(f"Missing expected House->Senate mover UUID {s['existing_id']} ({s['name']})")
            senate_mover_matches.append((db_r, s))
        elif s["kind"] in ("holdover", "reelected"):
            matches = upper_by_name.get(_norm_key(s["name"]), [])
            if not matches:
                raise RuntimeError(f"Missing returning Senator in DB: {s['name']} (SD {s['district']})")
            senate_returning_matches.append((matches[0], s))
        else:
            # 'new' non-House Senator: check if already inserted on an earlier run (idempotent!)
            existing_new = [
                r
                for r in upper_by_name.get(_norm_key(s["name"]), [])
                if normalize_district(r["district"]) == s["district"]
            ]
            if existing_new:
                senate_returning_matches.append((existing_new[0], s))
            else:
                senate_new_inserts.append(s)

    print(
        f"[5/6] Reconciliation plan:\n"
        f"      House returning updates : {len(house_returning_matches)}\n"
        f"      House new inserts       : {len(house_new_inserts)}\n"
        f"      House departing -> false: {len(departing_house_ids)}\n"
        f"      Senate returning updates: {len(senate_returning_matches)}\n"
        f"      Senate House->Sen movers: {len(senate_mover_matches)}\n"
        f"      Senate new inserts      : {len(senate_new_inserts)}\n"
        f"      Senate departing-> false: {len(DEPARTING_SENATE_IDS)}"
    )

    if args.dry_run:
        print("DRY RUN complete — no DB writes executed.")
        return

    # ------------------------------------------------------------------
    # STEP 1: Fix Brian Williams party bug + backfill 3 openstates_person_id
    # ------------------------------------------------------------------
    sql_step1: list[str] = [
        f"UPDATE public.legislation_legislators SET party = 'Democratic', updated_at = NOW() WHERE id = {sql_quote(BRIAN_WILLIAMS_ID)};"
    ]
    for uid, oid in OPENSTATES_ID_BACKFILLS.items():
        if uid in by_id and not by_id[uid].get("openstates_person_id"):
            sql_step1.append(
                f"UPDATE public.legislation_legislators SET openstates_person_id = {sql_quote(oid)}, updated_at = NOW() "
                f"WHERE id = {sql_quote(uid)} AND openstates_person_id IS NULL;"
            )
    client.sql_query("BEGIN;\n" + "\n".join(sql_step1) + "\nCOMMIT;")
    print(f"      Step 1 applied: Brian Williams party fix + {len(sql_step1)-1} openstates_person_id backfill(s).")

    # ------------------------------------------------------------------
    # STEP 2: Mark all departing 103rd GA Senators (12) & House (53) is_current=false
    # ------------------------------------------------------------------
    all_departing = sorted(DEPARTING_SENATE_IDS | departing_house_ids)
    if all_departing:
        id_list = ", ".join(sql_quote(x) for x in all_departing)
        client.sql_query(
            f"UPDATE public.legislation_legislators "
            f"SET is_current = false, session_term = '103rd', updated_at = NOW() "
            f"WHERE id IN ({id_list});"
        )
    print(f"      Step 2 applied: marked {len(all_departing)} departing 103rd GA rows is_current=false.")

    # ------------------------------------------------------------------
    # STEP 3: Promote 6 House -> Senate movers IN-PLACE on existing UUIDs
    # ------------------------------------------------------------------
    sql_step3: list[str] = []
    for db_r, s in senate_mover_matches:
        live = senate_live[s["district"]]
        existing_extras = dict(db_r.get("extras") or {})
        counties_text = live.get("counties_text")
        counties_list = parse_counties_list(counties_text)
        merged_extras = dict(existing_extras)
        if counties_list:
            merged_extras["counties"] = counties_list
        if counties_text:
            merged_extras["counties_text"] = counties_text
        merged_extras["former_house_district"] = s["former_house_district"]
        merged_extras["senate_id"] = s["senate_id"]
        if "homeTown" in merged_extras and "hometown" not in merged_extras:
            merged_extras["hometown"] = merged_extras["homeTown"]

        # Preserve authentic existing bio; add concise factual transition sentence if not already present
        existing_bio = clean_bio(db_r.get("biography"))
        lead_marker = f"Senate District {s['district']}"
        if existing_bio and lead_marker not in existing_bio and "Missouri Senate" not in existing_bio[:240]:
            bio_val = (
                f"Elected to the Missouri Senate in November 2026 to represent Senate District {s['district']}, "
                f"{s['name']} previously represented District {s['former_house_district']} in the Missouri House of Representatives.\n\n"
                + existing_bio
            )
        else:
            bio_val = existing_bio

        # Keep any 2026 House committee assignments for movers (from 261-CommitteeList.xml)
        mover_comms = house_261_comms.get((_norm_key(s["name"]), s["former_house_district"]), [])

        sql_step3.append(
            "UPDATE public.legislation_legislators SET "
            f"name = {sql_quote(s['name'])}, "
            f"first_name = {sql_quote(s['first_name'])}, "
            f"last_name = {sql_quote(s['last_name'])}, "
            f"chamber = 'upper', "
            f"district = {sql_quote(s['district'])}, "
            f"party = {sql_quote(s['party'])}, "
            f"title = 'Senator', "
            f"division_id = {sql_quote('ocd-division/country:us/state:mo/sldu:' + s['district'])}, "
            f"session_term = '104th', "
            f"is_current = true, "
            f"term_start_date = '2027-01-06', "
            f"term_end_date = '2031-01-08', "
            f"first_elected_year = 2026, "
            f"capitol_email = {sql_quote(s['email'])}, "
            f"capitol_phone = {sql_quote(s['phone'])}, "
            f"capitol_address = '201 W. Capitol Ave., Jefferson City, MO 65101', "
            f"legislature_url = {sql_quote(live['legislature_url'])}, "
            f"leadership_role = NULL, "
            f"extras = {sql_jsonb(merged_extras)}, "
            f"committees = {sql_jsonb(mover_comms)}, "
            f"biography = {sql_quote(bio_val)}, "
            f"updated_at = NOW() "
            f"WHERE id = {sql_quote(db_r['id'])};"
        )
    if sql_step3:
        client.sql_query("BEGIN;\n" + "\n".join(sql_step3) + "\nCOMMIT;")
    print(f"      Step 3 applied: promoted {len(sql_step3)} House -> Senate movers in-place.")

    # ------------------------------------------------------------------
    # STEP 4A: Update all 99 returning House incumbents IN-PLACE
    # ------------------------------------------------------------------
    sql_step4_house: list[str] = []
    for db_r, rec in house_returning_matches:
        existing_extras = dict(db_r.get("extras") or {})
        new_extras: dict[str, Any] = {}
        if existing_extras.get("gender"):
            new_extras["gender"] = existing_extras["gender"]
        if rec["hometown"]:
            new_extras["homeTown"] = rec["hometown"]
            new_extras["hometown"] = rec["hometown"]
        if rec["counties"]:
            new_extras["counties"] = rec["counties"]
        if rec["room"]:
            new_extras["room"] = rec["room"]
        if rec["legislative_assistant"]:
            new_extras["legislative_assistant"] = rec["legislative_assistant"]
        new_extras["years_served"] = rec["years_served"]

        # Bio: prefer official XML bio if non-empty; else preserve existing valid non-placeholder bio; else NULL
        existing_clean_bio = clean_bio(db_r.get("biography"))
        bio_val = rec["biography"] or existing_clean_bio

        # Committees from 261-CommitteeList.xml (check both current name and prior alias if applicable)
        comms = house_261_comms.get((_norm_key(rec["name"]), rec["district"]), [])
        if not comms:
            alias = HOUSE_NAME_ALIASES.get((rec["district"], _norm_key(rec["name"])))
            if alias:
                comms = house_261_comms.get((alias, rec["district"]), [])

        sql_step4_house.append(
            "UPDATE public.legislation_legislators SET "
            f"name = {sql_quote(rec['name'])}, "
            f"first_name = {sql_quote(rec['first_name'])}, "
            f"last_name = {sql_quote(rec['last_name'])}, "
            f"chamber = 'lower', "
            f"district = {sql_quote(rec['district'])}, "
            f"party = {sql_quote(rec['party'])}, "
            f"title = 'Representative', "
            f"division_id = {sql_quote('ocd-division/country:us/state:mo/sldl:' + rec['district'])}, "
            f"session_term = '104th', "
            f"is_current = true, "
            f"term_start_date = '2027-01-06', "
            f"term_end_date = '2029-01-03', "
            f"first_elected_year = {sql_quote(rec['first_elected_year'])}, "
            f"capitol_email = {sql_quote(rec['capitol_email'])}, "
            f"capitol_phone = {sql_quote(rec['capitol_phone'])}, "
            f"capitol_address = {sql_quote(rec['capitol_address'])}, "
            f"legislature_url = {sql_quote(rec['legislature_url'])}, "
            f"extras = {sql_jsonb(new_extras)}, "
            f"committees = {sql_jsonb(comms)}, "
            f"biography = {sql_quote(bio_val)}, "
            f"updated_at = NOW() "
            f"WHERE id = {sql_quote(db_r['id'])};"
        )
    if sql_step4_house:
        client.sql_query("BEGIN;\n" + "\n".join(sql_step4_house) + "\nCOMMIT;")
    print(f"      Step 4A applied: updated {len(sql_step4_house)} returning House rows in-place.")

    # ------------------------------------------------------------------
    # STEP 4B: Update all returning Senators (and already-inserted new Senators on re-run)
    # ------------------------------------------------------------------
    sql_step4_senate: list[str] = []
    for db_r, s in senate_returning_matches:
        live = senate_live[s["district"]]
        is_returning = s["kind"] in ("holdover", "reelected")
        os_rec = os_people.get(db_r.get("openstates_person_id") or "") or os_people.get(_norm_key(s["name"])) or {}
        os_email = (os_rec.get("email") or "").strip().lower()
        email = os_email if os_email.endswith("@senate.mo.gov") else (s["email"] or "").strip().lower()
        term_start = "2025-01-08" if s["kind"] == "holdover" else "2027-01-06"
        term_end = "2029-01-03" if s["kind"] == "holdover" else "2031-01-08"
        first_elected = live.get("first_elected_year") if is_returning else 2026
        if first_elected is None:
            first_elected = 2024 if s["kind"] == "holdover" else 2026

        existing_extras = dict(db_r.get("extras") or {})
        merged_extras = dict(existing_extras)
        if live.get("room"):
            merged_extras["room"] = live["room"]
        if live.get("counties_text"):
            merged_extras["counties_text"] = live["counties_text"]
            merged_extras["counties"] = parse_counties_list(live["counties_text"])
        if os_rec.get("hometown"):
            merged_extras["hometown"] = os_rec["hometown"]
            merged_extras["homeTown"] = os_rec["hometown"]
        if live.get("legislative_staff"):
            merged_extras["legislative_staff"] = live["legislative_staff"]
        if live.get("district_staff"):
            merged_extras["district_staff"] = live["district_staff"]
        merged_extras["senate_id"] = s["senate_id"]

        # Merge Senate committees + any 261-CommitteeList.xml joint committees not already present
        comms = list(live.get("committees") or [])
        seen_c = {c["name"].lower() for c in comms}
        for jc in senate_261_comms.get(_norm_key(s["name"]), []):
            if jc["name"].lower() not in seen_c:
                comms.append(jc)
                seen_c.add(jc["name"].lower())

        # District office from openstates if available
        dist_addr = db_r.get("district_address")
        dist_phone = db_r.get("district_phone")
        for off in os_rec.get("offices", []):
            if "district" in (off.get("classification") or "").lower():
                dist_addr = dist_addr or off.get("address")
                dist_phone = dist_phone or off.get("voice")

        # Biography: official live Senate bio -> existing valid non-placeholder bio -> candidate bio -> NULL
        existing_clean_bio = clean_bio(db_r.get("biography"))
        bio_val = live.get("biography") or existing_clean_bio
        if not bio_val:
            bio_val = find_candidate_bio(cand_by_seat, "upper", s["district"], s["first_name"], s["last_name"])

        phone = live.get("phone") or s["phone"]
        cap_addr = live.get("capitol_address") or "201 W. Capitol Ave., Jefferson City, MO 65101"

        sql_step4_senate.append(
            "UPDATE public.legislation_legislators SET "
            f"name = {sql_quote(s['name'])}, "
            f"first_name = {sql_quote(s['first_name'])}, "
            f"last_name = {sql_quote(s['last_name'])}, "
            f"chamber = 'upper', "
            f"district = {sql_quote(s['district'])}, "
            f"party = {sql_quote(s['party'])}, "
            f"title = 'Senator', "
            f"division_id = {sql_quote('ocd-division/country:us/state:mo/sldu:' + s['district'])}, "
            f"session_term = '104th', "
            f"is_current = true, "
            f"term_start_date = {sql_quote(term_start)}, "
            f"term_end_date = {sql_quote(term_end)}, "
            f"first_elected_year = {sql_quote(first_elected)}, "
            f"capitol_email = {sql_quote(email)}, "
            f"capitol_phone = {sql_quote(phone)}, "
            f"capitol_address = {sql_quote(cap_addr)}, "
            f"district_address = {sql_quote(dist_addr)}, "
            f"district_phone = {sql_quote(dist_phone)}, "
            f"legislature_url = {sql_quote(live['legislature_url'])}, "
            f"extras = {sql_jsonb(merged_extras)}, "
            f"committees = {sql_jsonb(comms)}, "
            f"biography = {sql_quote(bio_val)}, "
            f"updated_at = NOW() "
            f"WHERE id = {sql_quote(db_r['id'])};"
        )
    if sql_step4_senate:
        client.sql_query("BEGIN;\n" + "\n".join(sql_step4_senate) + "\nCOMMIT;")
    print(f"      Step 4B applied: updated {len(sql_step4_senate)} returning/existing Senate rows in-place.")

    # ------------------------------------------------------------------
    # STEP 5: Insert new House (64) & new non-House Senate (6) rows
    # ------------------------------------------------------------------
    sql_step5: list[str] = []
    for rec in house_new_inserts:
        extras: dict[str, Any] = {}
        if rec["hometown"]:
            extras["homeTown"] = rec["hometown"]
            extras["hometown"] = rec["hometown"]
        if rec["counties"]:
            extras["counties"] = rec["counties"]
        if rec["room"]:
            extras["room"] = rec["room"]
        if rec["legislative_assistant"]:
            extras["legislative_assistant"] = rec["legislative_assistant"]
        extras["years_served"] = rec["years_served"]

        bio_val = rec["biography"] or find_candidate_bio(
            cand_by_seat, "lower", rec["district"], rec["first_name"], rec["last_name"]
        )
        # Check openstates retired repo for returning former reps (Lovasco, Dinkins, Shawan)
        os_rec = os_people.get(_norm_key(rec["name"]))
        os_id = os_rec.get("id") if (os_rec and rec["years_served"] > 0) else None

        sql_step5.append(
            "INSERT INTO public.legislation_legislators ("
            "name, first_name, last_name, chamber, district, party, title, "
            "division_id, session_term, is_current, term_start_date, term_end_date, "
            "first_elected_year, capitol_email, capitol_phone, capitol_address, "
            "legislature_url, extras, committees, biography, openstates_person_id, "
            "bills_sponsored_count, bills_cosponsored_count"
            ") VALUES ("
            f"{sql_quote(rec['name'])}, {sql_quote(rec['first_name'])}, {sql_quote(rec['last_name'])}, "
            f"'lower', {sql_quote(rec['district'])}, {sql_quote(rec['party'])}, 'Representative', "
            f"{sql_quote('ocd-division/country:us/state:mo/sldl:' + rec['district'])}, "
            f"'104th', true, '2027-01-06', '2029-01-03', "
            f"{sql_quote(rec['first_elected_year'])}, {sql_quote(rec['capitol_email'])}, "
            f"{sql_quote(rec['capitol_phone'])}, {sql_quote(rec['capitol_address'])}, "
            f"{sql_quote(rec['legislature_url'])}, {sql_jsonb(extras)}, '[]'::jsonb, "
            f"{sql_quote(bio_val)}, {sql_quote(os_id)}, 0, 0"
            ");"
        )

    for s in senate_new_inserts:
        live = senate_live[s["district"]]
        extras = {"senate_id": s["senate_id"]}
        if live.get("counties_text"):
            extras["counties_text"] = live["counties_text"]
            extras["counties"] = parse_counties_list(live["counties_text"])
        if live.get("years_of_service"):
            extras["years_of_service"] = live["years_of_service"]

        bio_val = find_candidate_bio(cand_by_seat, "upper", s["district"], s["first_name"], s["last_name"])
        os_id = s.get("openstates_person_id")

        sql_step5.append(
            "INSERT INTO public.legislation_legislators ("
            "name, first_name, last_name, chamber, district, party, title, "
            "division_id, session_term, is_current, term_start_date, term_end_date, "
            "first_elected_year, capitol_email, capitol_phone, capitol_address, "
            "legislature_url, extras, committees, biography, openstates_person_id, "
            "bills_sponsored_count, bills_cosponsored_count"
            ") VALUES ("
            f"{sql_quote(s['name'])}, {sql_quote(s['first_name'])}, {sql_quote(s['last_name'])}, "
            f"'upper', {sql_quote(s['district'])}, {sql_quote(s['party'])}, 'Senator', "
            f"{sql_quote('ocd-division/country:us/state:mo/sldu:' + s['district'])}, "
            f"'104th', true, '2027-01-06', '2031-01-08', "
            f"2026, {sql_quote(s['email'])}, {sql_quote(s['phone'])}, "
            f"'201 W. Capitol Ave., Jefferson City, MO 65101', "
            f"{sql_quote(live['legislature_url'])}, {sql_jsonb(extras)}, '[]'::jsonb, "
            f"{sql_quote(bio_val)}, {sql_quote(os_id)}, 0, 0"
            ");"
        )

    if sql_step5:
        client.sql_query("BEGIN;\n" + "\n".join(sql_step5) + "\nCOMMIT;")
    print(f"      Step 5 applied: inserted {len(house_new_inserts)} House + {len(senate_new_inserts)} Senate new rows.")

    # ------------------------------------------------------------------
    # STEP 6: Clear stale 103rd leadership on current rows & set verified 104th leadership
    # ------------------------------------------------------------------
    sql_step6: list[str] = [
        "UPDATE public.legislation_legislators SET leadership_role = NULL, updated_at = NOW() WHERE is_current = true;"
    ]
    for dist, role in HOUSE_LEADERSHIP_104TH.items():
        sql_step6.append(
            f"UPDATE public.legislation_legislators SET leadership_role = {sql_quote(role)}, updated_at = NOW() "
            f"WHERE is_current = true AND chamber = 'lower' AND district = {sql_quote(dist)};"
        )
    for dist, role in SENATE_LEADERSHIP_104TH.items():
        sql_step6.append(
            f"UPDATE public.legislation_legislators SET leadership_role = {sql_quote(role)}, updated_at = NOW() "
            f"WHERE is_current = true AND chamber = 'upper' AND district = {sql_quote(dist)};"
        )
    client.sql_query("BEGIN;\n" + "\n".join(sql_step6) + "\nCOMMIT;")
    print(
        f"[6/6] Step 6 applied: cleared stale leadership and set "
        f"{len(HOUSE_LEADERSHIP_104TH)} House + {len(SENATE_LEADERSHIP_104TH)} Senate 104th GA leaders."
    )

    # Quick post-run summary
    summary = client.sql_query(
        """
        SELECT
          count(*) FILTER (WHERE is_current = true AND chamber = 'lower') AS lower_curr,
          count(*) FILTER (WHERE is_current = true AND chamber = 'upper') AS upper_curr,
          count(*) FILTER (WHERE is_current = false) AS former_cnt,
          count(*) FILTER (WHERE is_current = true AND jsonb_array_length(committees) > 0) AS with_comms,
          count(*) FILTER (WHERE is_current = true AND chamber = 'lower' AND leadership_role IS NOT NULL) AS house_leaders,
          count(*) FILTER (WHERE is_current = true AND chamber = 'upper' AND leadership_role IS NOT NULL) AS senate_leaders,
          count(*) FILTER (WHERE is_current = true AND length(btrim(coalesce(biography,''))) >= 80) AS with_bio
        FROM public.legislation_legislators;
        """
    )[0]
    print("POST-RECONCILE SUMMARY:", json.dumps(summary))


if __name__ == "__main__":
    main()
