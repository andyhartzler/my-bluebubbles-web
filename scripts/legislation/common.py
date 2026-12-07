#!/usr/bin/env python3
"""Shared helpers for Missouri 104th GA legislator roster, photo, and candidate scripts.

Strictly siloed to MoYD Supabase project `faajpcarasilbfndzkmd` using credentials
loaded from `~/.config/moyd/env`. Never prints or logs secret values.
"""

from __future__ import annotations

import hashlib
import http.client
import io
import json
import os
import re
import socket
import ssl
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

from PIL import Image

EXPECTED_MOYD_REF = "faajpcarasilbfndzkmd"
ENV_PATH = Path.home() / ".config" / "moyd" / "env"
STORAGE_BUCKET = "legislator-photos"
STORAGE_PUBLIC_PREFIX = (
    f"https://{EXPECTED_MOYD_REF}.supabase.co/storage/v1/object/public/{STORAGE_BUCKET}/"
)
MANAGEMENT_API_BASE = f"https://api.supabase.com/v1/projects/{EXPECTED_MOYD_REF}"

USER_AGENT = (
    "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)
SUPABASE_USER_AGENT = "moyd-legislation-sync/1.0"

MAX_PHOTO_BYTES = 5 * 1024 * 1024  # 5 MB bucket limit
MIN_PHOTO_BYTES = 1000
MIN_IMAGE_DIM = 40


class SecretRedactor:
    """Redacts loaded secret values and token prefixes from any error output."""

    _PATTERNS = (
        re.compile(r"sbp_[A-Za-z0-9_-]{8,}"),
        re.compile(r"sb_secret_[A-Za-z0-9_-]{8,}"),
        re.compile(r"eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{6,}"),
        re.compile(r"Bearer\s+[A-Za-z0-9._-]{12,}", re.IGNORECASE),
    )

    def __init__(self, secrets: list[str] | None = None) -> None:
        self._secrets = [s for s in (secrets or []) if s and len(s) >= 8]

    def redact(self, text: str) -> str:
        out = str(text)
        for sec in self._secrets:
            out = out.replace(sec, "[REDACTED]")
        for pat in self._PATTERNS:
            out = pat.sub("[REDACTED]", out)
        return out


def load_moyd_env(env_path: Path = ENV_PATH) -> tuple[dict[str, str], SecretRedactor]:
    """Load ~/.config/moyd/env and verify strict siloing to faajpcarasilbfndzkmd."""
    if not env_path.exists():
        raise FileNotFoundError(f"MoYD env file not found: {env_path}")

    env: dict[str, str] = {}
    for raw_line in env_path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[len("export ") :].strip()
        if "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
            v = v[1:-1]
        env[k] = v

    ref = env.get("MOYD_SUPABASE_REF", "").strip()
    url = env.get("MOYD_SUPABASE_URL", "").strip().rstrip("/")
    secret_key = env.get("MOYD_SUPABASE_SECRET_KEY", "").strip()
    access_token = env.get("SUPABASE_ACCESS_TOKEN", "").strip()

    if ref != EXPECTED_MOYD_REF:
        raise RuntimeError(
            f"Refusing to run: MOYD_SUPABASE_REF={ref!r} != {EXPECTED_MOYD_REF!r}"
        )
    if EXPECTED_MOYD_REF not in url or "ordiiwaxtocnzgwweprk" in url:
        raise RuntimeError(f"Refusing to run: invalid MOYD_SUPABASE_URL={url!r}")
    if not secret_key or not access_token:
        raise RuntimeError("Missing MOYD_SUPABASE_SECRET_KEY or SUPABASE_ACCESS_TOKEN")

    redactor = SecretRedactor(
        [
            secret_key,
            access_token,
            env.get("MOYD_VERCEL_TOKEN", ""),
            env.get("MOYD_SENTRY_TOKEN", ""),
            env.get("MOYD_DIGITALOCEAN_TOKEN", ""),
        ]
    )
    return env, redactor


class MoydClient:
    """Client for MoYD Supabase Management API, PostgREST, and Storage REST."""

    def __init__(self) -> None:
        self.env, self.redactor = load_moyd_env()
        self.supabase_url = self.env["MOYD_SUPABASE_URL"].rstrip("/")
        self._secret_key = self.env["MOYD_SUPABASE_SECRET_KEY"]
        self._access_token = self.env["SUPABASE_ACCESS_TOKEN"]

    def storage_public_url(self, storage_path: str) -> str:
        return f"{STORAGE_PUBLIC_PREFIX}{storage_path.lstrip('/')}"

    def sql_query(self, sql: str, retries: int = 4) -> list[dict[str, Any]]:
        """Execute SQL via Supabase Management API against faajpcarasilbfndzkmd."""
        url = f"{MANAGEMENT_API_BASE}/database/query"
        body = json.dumps({"query": sql}).encode("utf-8")
        headers = {
            "Authorization": f"Bearer {self._access_token}",
            "Content-Type": "application/json",
            "Accept": "application/json",
            "User-Agent": SUPABASE_USER_AGENT,
        }
        last_err: Exception | None = None
        for attempt in range(retries):
            req = urllib.request.Request(url, data=body, headers=headers, method="POST")
            try:
                with urllib.request.urlopen(req, timeout=60) as resp:
                    raw = resp.read().decode("utf-8")
                    if not raw.strip():
                        return []
                    parsed = json.loads(raw)
                    return parsed if isinstance(parsed, list) else [parsed]
            except urllib.error.HTTPError as exc:
                err_body = exc.read().decode("utf-8", errors="replace")
                msg = self.redactor.redact(f"HTTP {exc.code}: {err_body[:400]}")
                last_err = RuntimeError(f"Management API SQL error: {msg}")
                if exc.code in (429, 500, 502, 503, 504) and attempt + 1 < retries:
                    time.sleep(1.5 * (2**attempt))
                    continue
                raise last_err from None
            except Exception as exc:
                last_err = RuntimeError(self.redactor.redact(str(exc)))
                if attempt + 1 < retries:
                    time.sleep(1.5 * (2**attempt))
                    continue
                raise last_err from None
        raise last_err or RuntimeError("SQL query failed")

    def postgrest_get_all(
        self,
        table: str,
        select: str = "*",
        params: dict[str, str] | None = None,
        page_size: int = 1000,
    ) -> list[dict[str, Any]]:
        """Paginated PostgREST GET returning all matching rows."""
        out: list[dict[str, Any]] = []
        offset = 0
        base_params = {"select": select}
        if params:
            base_params.update(params)
        qs = urllib.parse.urlencode(base_params, safe="(),.*:")
        url = f"{self.supabase_url}/rest/v1/{table}?{qs}"

        while True:
            headers = {
                "apikey": self._secret_key,
                "Authorization": f"Bearer {self._secret_key}",
                "Accept": "application/json",
                "Range-Unit": "items",
                "Range": f"{offset}-{offset + page_size - 1}",
                "User-Agent": SUPABASE_USER_AGENT,
            }
            req = urllib.request.Request(url, headers=headers, method="GET")
            try:
                with urllib.request.urlopen(req, timeout=45) as resp:
                    rows = json.loads(resp.read().decode("utf-8"))
                    if not isinstance(rows, list):
                        break
                    out.extend(rows)
                    if len(rows) < page_size:
                        break
                    offset += page_size
            except urllib.error.HTTPError as exc:
                if exc.code == 416:  # Range Not Satisfiable (exact page boundary)
                    break
                err_body = exc.read().decode("utf-8", errors="replace")
                raise RuntimeError(
                    self.redactor.redact(f"PostgREST GET {table} HTTP {exc.code}: {err_body[:300]}")
                ) from None
        return out

    def postgrest_patch(
        self,
        table: str,
        filters: dict[str, str],
        payload: dict[str, Any],
        retries: int = 3,
    ) -> list[dict[str, Any]]:
        """Patch rows in PostgREST matching filter expressions (e.g. {'id': 'eq.<uuid>'})."""
        qs = urllib.parse.urlencode(filters, safe="(),.*:")
        url = f"{self.supabase_url}/rest/v1/{table}?{qs}"
        body = json.dumps(payload).encode("utf-8")
        headers = {
            "apikey": self._secret_key,
            "Authorization": f"Bearer {self._secret_key}",
            "Content-Type": "application/json",
            "Accept": "application/json",
            "Prefer": "return=representation",
            "User-Agent": SUPABASE_USER_AGENT,
        }
        last_err: Exception | None = None
        for attempt in range(retries):
            req = urllib.request.Request(url, data=body, headers=headers, method="PATCH")
            try:
                with urllib.request.urlopen(req, timeout=45) as resp:
                    raw = resp.read().decode("utf-8")
                    return json.loads(raw) if raw.strip() else []
            except urllib.error.HTTPError as exc:
                err_body = exc.read().decode("utf-8", errors="replace")
                last_err = RuntimeError(
                    self.redactor.redact(f"PostgREST PATCH {table} HTTP {exc.code}: {err_body[:400]}")
                )
                if exc.code in (429, 500, 502, 503, 504) and attempt + 1 < retries:
                    time.sleep(1.5 * (2**attempt))
                    continue
                raise last_err from None
            except Exception as exc:
                last_err = RuntimeError(self.redactor.redact(str(exc)))
                if attempt + 1 < retries:
                    time.sleep(1.5 * (2**attempt))
                    continue
                raise last_err from None
        raise last_err or RuntimeError(f"PostgREST PATCH {table} failed")

    def postgrest_insert(
        self,
        table: str,
        payload: dict[str, Any] | list[dict[str, Any]],
        retries: int = 3,
    ) -> list[dict[str, Any]]:
        """Insert one or more rows via PostgREST and return created representations."""
        url = f"{self.supabase_url}/rest/v1/{table}"
        body = json.dumps(payload).encode("utf-8")
        headers = {
            "apikey": self._secret_key,
            "Authorization": f"Bearer {self._secret_key}",
            "Content-Type": "application/json",
            "Accept": "application/json",
            "Prefer": "return=representation",
            "User-Agent": SUPABASE_USER_AGENT,
        }
        last_err: Exception | None = None
        for attempt in range(retries):
            req = urllib.request.Request(url, data=body, headers=headers, method="POST")
            try:
                with urllib.request.urlopen(req, timeout=45) as resp:
                    raw = resp.read().decode("utf-8")
                    parsed = json.loads(raw) if raw.strip() else []
                    return parsed if isinstance(parsed, list) else [parsed]
            except urllib.error.HTTPError as exc:
                err_body = exc.read().decode("utf-8", errors="replace")
                last_err = RuntimeError(
                    self.redactor.redact(f"PostgREST INSERT {table} HTTP {exc.code}: {err_body[:400]}")
                )
                if exc.code in (429, 500, 502, 503, 504) and attempt + 1 < retries:
                    time.sleep(1.5 * (2**attempt))
                    continue
                raise last_err from None
            except Exception as exc:
                last_err = RuntimeError(self.redactor.redact(str(exc)))
                if attempt + 1 < retries:
                    time.sleep(1.5 * (2**attempt))
                    continue
                raise last_err from None
        raise last_err or RuntimeError(f"PostgREST INSERT {table} failed")

    def storage_upload(
        self,
        obj_path: str,
        data: bytes,
        content_type: str,
        bucket: str = STORAGE_BUCKET,
        retries: int = 3,
    ) -> str:
        """Upload/upsert bytes into Supabase Storage and return public URL."""
        clean_path = obj_path.lstrip("/")
        encoded_path = "/".join(urllib.parse.quote(seg, safe="") for seg in clean_path.split("/"))
        url = f"{self.supabase_url}/storage/v1/object/{bucket}/{encoded_path}"
        # Strip any charset suffix (e.g. 'image/png; charset=Windows-1252')
        clean_ct = content_type.split(";", 1)[0].strip().lower()
        headers = {
            "apikey": self._secret_key,
            "Authorization": f"Bearer {self._secret_key}",
            "Content-Type": clean_ct,
            "x-upsert": "true",
            "cache-control": "public, max-age=86400",
            "User-Agent": SUPABASE_USER_AGENT,
        }
        last_err: Exception | None = None
        for attempt in range(retries):
            req = urllib.request.Request(url, data=data, headers=headers, method="POST")
            try:
                with urllib.request.urlopen(req, timeout=60) as resp:
                    resp.read()
                    return self.storage_public_url(clean_path)
            except urllib.error.HTTPError as exc:
                err_body = exc.read().decode("utf-8", errors="replace")
                last_err = RuntimeError(
                    self.redactor.redact(
                        f"Storage upload {bucket}/{clean_path} HTTP {exc.code}: {err_body[:300]}"
                    )
                )
                if exc.code in (429, 500, 502, 503, 504) and attempt + 1 < retries:
                    time.sleep(1.5 * (2**attempt))
                    continue
                raise last_err from None
            except Exception as exc:
                last_err = RuntimeError(self.redactor.redact(str(exc)))
                if attempt + 1 < retries:
                    time.sleep(1.5 * (2**attempt))
                    continue
                raise last_err from None
        raise last_err or RuntimeError(f"Storage upload failed: {clean_path}")


class _IPv4HTTPSConnection(http.client.HTTPSConnection):
    """HTTPSConnection forced to IPv4 (AF_INET) to avoid IPv6 hangs on senate.mo.gov."""

    def connect(self) -> None:
        infos = socket.getaddrinfo(
            self.host, self.port, socket.AF_INET, socket.SOCK_STREAM
        )
        if not infos:
            raise OSError(f"No IPv4 address resolved for {self.host}")
        last_err: Exception | None = None
        for family, socktype, proto, _, sockaddr in infos:
            sock = None
            try:
                sock = socket.socket(family, socktype, proto)
                sock.settimeout(self.timeout)
                sock.connect(sockaddr)
                self.sock = self._context.wrap_socket(sock, server_hostname=self.host)
                return
            except OSError as exc:
                last_err = exc
                if sock is not None:
                    sock.close()
        raise last_err or OSError(f"IPv4 connect failed for {self.host}")


class _IPv4HTTPSHandler(urllib.request.HTTPSHandler):
    def https_open(self, req: urllib.request.Request) -> http.client.HTTPResponse:
        return self.do_open(
            lambda host, **kw: _IPv4HTTPSConnection(
                host, context=ssl.create_default_context(), **kw
            ),
            req,
        )


_IPV4_OPENER = urllib.request.build_opener(_IPv4HTTPSHandler())


def fetch_url(
    url: str,
    *,
    force_ipv4: bool = False,
    timeout: float = 25.0,
    retries: int = 4,
    headers: dict[str, str] | None = None,
    method: str = "GET",
) -> tuple[int, dict[str, str], bytes]:
    """Fetch a URL with retries, exponential backoff, and optional forced IPv4."""
    req_headers = {"User-Agent": USER_AGENT, "Accept": "*/*"}
    if headers:
        req_headers.update(headers)

    last_err: Exception | None = None
    for attempt in range(retries):
        req = urllib.request.Request(url, headers=req_headers, method=method)
        try:
            opener = _IPV4_OPENER if force_ipv4 else None
            ctx_mgr = (
                opener.open(req, timeout=timeout)
                if opener is not None
                else urllib.request.urlopen(req, timeout=timeout)
            )
            with ctx_mgr as resp:
                status = getattr(resp, "status", resp.getcode())
                resp_headers = {k.lower(): v for k, v in resp.headers.items()}
                data = b"" if method == "HEAD" else resp.read()
                return int(status), resp_headers, data
        except urllib.error.HTTPError as exc:
            if exc.code in (429, 500, 502, 503, 504) and attempt + 1 < retries:
                time.sleep(1.2 * (2**attempt))
                last_err = exc
                continue
            resp_headers = {k.lower(): v for k, v in exc.headers.items()} if exc.headers else {}
            data = exc.read() if method != "HEAD" else b""
            return int(exc.code), resp_headers, data
        except Exception as exc:
            last_err = exc
            if attempt + 1 < retries:
                time.sleep(1.2 * (2**attempt))
                continue
            raise
    raise last_err or RuntimeError(f"Failed fetching {url}")


def normalize_party(raw: str | None) -> str:
    """Normalize raw party text (including House XML 'Democrat') to canonical enum."""
    val = (raw or "").strip().lower()
    if "democrat" in val or val == "d":
        return "Democratic"
    if "republican" in val or val == "r":
        return "Republican"
    if "independent" in val or val == "i":
        return "Independent"
    raise ValueError(f"Unrecognized party value: {raw!r}")


def normalize_district(raw: str | int | None) -> str:
    """Normalize district to canonical unpadded positive integer string ('1'..'163')."""
    s = str(raw or "").strip()
    digits = re.sub(r"\D+", "", s)
    if not digits:
        raise ValueError(f"Invalid district: {raw!r}")
    num = int(digits)
    if num <= 0:
        raise ValueError(f"Non-positive district: {raw!r}")
    return str(num)


def clean_house_address(raw: str | None) -> str:
    """Strip awkward empty 'Room , ' from House XML CapitolAddress."""
    addr = re.sub(r"\s+", " ", (raw or "").strip())
    addr = re.sub(r",\s*Room\s*,\s*", ", ", addr, flags=re.IGNORECASE)
    addr = re.sub(r"\s+,", ",", addr)
    return addr.strip()


def extract_house_room(raw: str | None) -> str | None:
    """Extract room code like '313-3', '233-A', '130-DB' from House XML CapitolAddress."""
    m = re.search(r"Room\s+([0-9A-Za-z-]+)\s*,", raw or "", flags=re.IGNORECASE)
    return m.group(1).strip() if m else None


def clean_bio(raw: str | None) -> str | None:
    """Normalize line breaks and whitespace on biographies; return None if empty/placeholder."""
    if not raw:
        return None
    text = raw.replace("\r\n", "\n").replace("\r", "\n").replace("\xa0", " ")
    lines = [re.sub(r"[ \t]{2,}", " ", ln).rstrip() for ln in text.split("\n")]
    text = "\n".join(lines)
    text = re.sub(r"\n{3,}", "\n\n", text).strip()
    if not text:
        return None
    if re.search(
        r"(no biography|biography (is )?(not|un)available|coming soon|to be determined|^tbd$|^n/?a$|placeholder|lorem ipsum|not yet available|bio unavailable)",
        text,
        re.IGNORECASE,
    ):
        return None
    return text


def validate_and_prepare_image(raw_bytes: bytes) -> tuple[bytes, str, str, tuple[int, int]]:
    """Validate genuine portrait image bytes using Pillow.

    Returns (prepared_bytes, ext, mime_type, (width, height)).
    Converts unsupported formats (e.g. GIF/BMP) or >5MB files to JPEG.
    Raises ValueError if invalid, corrupted, too small, or exceeds bucket limits.
    """
    if not raw_bytes or len(raw_bytes) < MIN_PHOTO_BYTES:
        raise ValueError(f"Image too small: {len(raw_bytes)} bytes")

    try:
        with Image.open(io.BytesIO(raw_bytes)) as img:
            img.verify()
        with Image.open(io.BytesIO(raw_bytes)) as img:
            fmt = (img.format or "").upper()
            width, height = img.size
            if width < MIN_IMAGE_DIM or height < MIN_IMAGE_DIM:
                raise ValueError(f"Image dimensions too small: {width}x{height}")

            # Keep clean JPEG/PNG/WebP directly when within 5MB bucket cap.
            if fmt == "JPEG" and len(raw_bytes) <= MAX_PHOTO_BYTES:
                return raw_bytes, "jpg", "image/jpeg", (width, height)
            if fmt == "PNG" and len(raw_bytes) <= MAX_PHOTO_BYTES:
                return raw_bytes, "png", "image/png", (width, height)
            if fmt == "WEBP" and len(raw_bytes) <= MAX_PHOTO_BYTES:
                return raw_bytes, "webp", "image/webp", (width, height)

            # Convert other formats or oversized files to clean RGB JPEG.
            rgb = img.convert("RGB")
            if max(width, height) > 1600:
                rgb.thumbnail((1600, 1600), Image.Resampling.LANCZOS)
            out = io.BytesIO()
            rgb.save(out, format="JPEG", quality=88, optimize=True)
            data = out.getvalue()
            if len(data) < MIN_PHOTO_BYTES or len(data) > MAX_PHOTO_BYTES:
                raise ValueError(f"Converted JPEG size out of bounds: {len(data)} bytes")
            return data, "jpg", "image/jpeg", rgb.size
    except ValueError:
        raise
    except Exception as exc:
        raise ValueError(f"Invalid image payload: {exc}") from exc


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sql_quote(value: Any) -> str:
    """Safely format a scalar/JSON value as a PostgreSQL literal."""
    if value is None:
        return "NULL"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return str(value)
    s = str(value).replace("'", "''")
    return f"'{s}'"


def sql_jsonb(value: Any) -> str:
    return f"{sql_quote(json.dumps(value, ensure_ascii=False))}::jsonb"
