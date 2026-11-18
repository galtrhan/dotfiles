#!/usr/bin/env python3
"""QuickShell Cursor usage widget: fetch plan pools from cursor.com/api/usage-summary."""

from __future__ import annotations

import base64
import hashlib
import json
import os
import re
import sqlite3
import subprocess
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

USAGE_URL = "https://cursor.com/api/usage-summary"
HTTP_TIMEOUT_SEC = 10
FALLBACK_UA_VERSION = "2026.05.24-dda726e"
SEALED_PREFIX = "cursor-safe-storage:v1:"
_CURSOR_UA: str | None = None


def state_db_path() -> Path:
    config = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config"))
    return config / "Cursor" / "User" / "globalStorage" / "state.vscdb"


def linux_oscrypt_password() -> str | None:
    """Read Chromium/Electron OSCrypt master password from libsecret."""
    try:
        out = subprocess.run(
            ["secret-tool", "lookup", "application", "cursor"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    password = out.stdout.rstrip("\n")
    return password or None


def decrypt_linux_oscrypt(blob: bytes, password: str) -> str:
    """Decrypt Electron safeStorage payload (Linux v10/v11 AES-128-CBC)."""
    if len(blob) < 4 or blob[:3] not in (b"v10", b"v11"):
        raise ValueError("unsupported safeStorage envelope")

    key = hashlib.pbkdf2_hmac("sha1", password.encode("utf-8"), b"saltysalt", 1, dklen=16)
    ciphertext = blob[3:]
    try:
        out = subprocess.run(
            [
                "openssl",
                "enc",
                "-aes-128-cbc",
                "-d",
                "-K",
                key.hex(),
                "-iv",
                "20" * 16,
            ],
            input=ciphertext,
            capture_output=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise ValueError(f"openssl decrypt failed: {exc}") from exc
    if out.returncode != 0:
        detail = out.stderr.decode("utf-8", "replace").strip() or f"exit {out.returncode}"
        raise ValueError(f"openssl decrypt failed: {detail}")
    return out.stdout.decode("utf-8")


def unwrap_access_token(raw_token: str) -> str:
    """Return a JWT, decrypting Cursor's sealed safeStorage form when needed."""
    token = raw_token.strip().strip('"')
    if token.lower().startswith("bearer "):
        token = token[7:].strip()
    if not token.startswith(SEALED_PREFIX):
        return token

    try:
        blob = base64.b64decode(token[len(SEALED_PREFIX) :])
    except Exception as exc:
        raise ValueError("sealed Cursor access token is not valid base64") from exc

    password = linux_oscrypt_password()
    if not password:
        raise ValueError(
            "Cursor access token is encrypted, but libsecret has no "
            "'application=cursor' OSCrypt password"
        )
    return decrypt_linux_oscrypt(blob, password)


def cursor_agent_ua() -> str:
    global _CURSOR_UA
    if _CURSOR_UA is not None:
        return _CURSOR_UA

    try:
        out = subprocess.run(
            ["cursor-agent", "--version"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        version = out.stdout.strip().split()[-1] if out.stdout.strip() else ""
        if version:
            _CURSOR_UA = f"cursor-agent/{version}"
            return _CURSOR_UA
    except (OSError, subprocess.SubprocessError):
        pass

    _CURSOR_UA = f"cursor-agent/{FALLBACK_UA_VERSION}"
    return _CURSOR_UA


def fail(status: str, error: str) -> None:
    print(
        json.dumps(
            {
                "status": status,
                "error": error,
                "account": None,
                "plan": None,
                "renewsAt": None,
                "meters": [],
            }
        )
    )


def jwt_claims(token: str) -> dict[str, Any]:
    payload = token.split(".")[1]
    payload += "=" * (-len(payload) % 4)
    return json.loads(base64.urlsafe_b64decode(payload))


def read_state_keys(path: Path, keys: list[str]) -> dict[str, str | None]:
    placeholders = ",".join("?" * len(keys))
    con = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    try:
        rows = con.execute(
            f"SELECT key, value FROM ItemTable WHERE key IN ({placeholders})",
            keys,
        ).fetchall()
        out: dict[str, str | None] = {key: None for key in keys}
        for key, value in rows:
            if isinstance(value, bytes):
                value = value.decode("utf-8", "replace")
            out[key] = value
        return out
    finally:
        con.close()


def extract_percent(message: str | None) -> float | None:
    if not message:
        return None
    match = re.search(r"(\d+(?:\.\d+)?)\s*%", message)
    if not match:
        return None
    return float(match.group(1))


def meter(pool_id: str, title: str, used_percent: float) -> dict[str, Any]:
    used = max(0.0, min(100.0, used_percent))
    return {"id": pool_id, "title": title, "percent": used / 100.0}


def renews_at(summary: dict[str, Any]) -> str | None:
    end = summary.get("billingCycleEnd")
    if isinstance(end, str) and end.strip():
        return end.strip()
    return None


def meters_from_summary(summary: dict[str, Any]) -> list[dict[str, Any]]:
    individual = summary.get("individualUsage") or {}
    plan = individual.get("plan") or {}
    meters: list[dict[str, Any]] = []

    auto = plan.get("autoPercentUsed")
    if auto is not None:
        meters.append(meter("included", "Auto + Composer", float(auto)))

    api = plan.get("apiPercentUsed")
    if api is not None:
        meters.append(meter("api", "API pool", float(api)))

    if not meters:
        auto_msg = summary.get("autoModelSelectedDisplayMessage")
        named_msg = summary.get("namedModelSelectedDisplayMessage")
        auto_pct = extract_percent(auto_msg if isinstance(auto_msg, str) else None)
        named_pct = extract_percent(named_msg if isinstance(named_msg, str) else None)
        if auto_pct is not None:
            meters.append(meter("included", "Auto + Composer", auto_pct))
        if named_pct is not None:
            meters.append(meter("api", "API pool", named_pct))

    return meters


def main() -> None:
    path = state_db_path()
    if not path.exists():
        fail("auth", f"Cursor state database not found at {path}. Sign in to the Cursor app.")
        return

    try:
        values = read_state_keys(
            path,
            [
                "cursorAuth/accessToken",
                "cursorAuth/cachedEmail",
                "cursorAuth/stripeMembershipType",
            ],
        )
    except sqlite3.Error as exc:
        fail("auth", f"Failed to read Cursor state database at {path}: {exc}")
        return

    raw_token = values.get("cursorAuth/accessToken")
    if not raw_token:
        fail("auth", "Cursor auth not found. Sign in to the Cursor app.")
        return

    try:
        token = unwrap_access_token(raw_token)
    except ValueError as exc:
        fail("auth", str(exc))
        return

    try:
        claims = jwt_claims(token)
    except (IndexError, json.JSONDecodeError, ValueError):
        fail("auth", "Cursor access token is malformed.")
        return

    sub = claims.get("sub")
    if not isinstance(sub, str) or not sub.strip():
        fail("auth", "Cursor access token is missing sub.")
        return

    uid = sub.rsplit("|", 1)[-1].strip()
    if not uid:
        fail("auth", "Cursor access token is missing a user id subject.")
        return

    cookie = f"WorkosCursorSessionToken={uid}%3A%3A{token}"
    email = (values.get("cursorAuth/cachedEmail") or "").strip() or None
    membership = (values.get("cursorAuth/stripeMembershipType") or "").strip() or None

    req = urllib.request.Request(
        USAGE_URL,
        headers={
            "Accept": "application/json",
            "Cookie": cookie,
            "User-Agent": cursor_agent_ua(),
        },
    )

    try:
        with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_SEC) as resp:
            summary = json.loads(resp.read().decode())
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403):
            fail("auth", "Cursor session was rejected. Open Cursor and sign in again.")
        else:
            fail("error", f"HTTP {exc.code}")
        return
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as exc:
        fail("error", str(exc))
        return

    meters = meters_from_summary(summary)
    plan = summary.get("membershipType")
    if not isinstance(plan, str):
        plan = membership

    print(
        json.dumps(
            {
                "status": "ok",
                "error": None,
                "account": email,
                "plan": plan,
                "renewsAt": renews_at(summary),
                "meters": meters,
            }
        )
    )


if __name__ == "__main__":
    main()
