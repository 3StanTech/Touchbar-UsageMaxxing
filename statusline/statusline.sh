#!/usr/bin/env python3
"""Shared status line for Grok Build, Claude Code, and the Usage Touch Bar.

Grok shares a billing usage cache and request budget between the terminal
statusline and Touch Bar.
Claude 5h/7d prefer stdin rate_limits, then the OAuth usage API, then the
cache those writes share with the Touch Bar. Never print a token.
"""
from __future__ import annotations

import base64
import hashlib
import json
import math
import signal
import shutil
import argparse
import ipaddress
import fcntl
import os
import re
import subprocess
import sys
import tempfile
import time
import uuid
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from contextlib import contextmanager, suppress
from ctypes import CDLL, POINTER, byref, c_char_p, c_int32, c_long, c_uint32, c_void_p
from email.utils import parsedate_to_datetime
from functools import lru_cache
from pathlib import Path

CLAUDE_CACHE_TTL_S = 60
BAR_WIDTH = 10
COMPACT_BAR_WIDTH = 8
DUAL_BAR_WIDTH = 4
FETCH_TIMEOUT_S = 2.5
CREDITS_URL = "https://cli-chat-proxy.grok.com/v1/billing?format=credits&include=usage"
SUBS_URL = "https://grok.com/rest/subscriptions"
CODEX_USAGE_URL = "https://chatgpt.com/backend-api/wham/usage"
CLAUDE_USAGE_URL = "https://api.anthropic.com/api/oauth/usage"
CLAUDE_BETA = "oauth-2025-04-20"
# Claude Code's own OAuth client, endpoint and Keychain item (CLI 2.1.299).
CLAUDE_TOKEN_URL = "https://platform.claude.com/v1/oauth/token"
CLAUDE_CLIENT_ID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
CLAUDE_KEYCHAIN_SERVICE = "Claude Code-credentials"
SECURITY_STDIN_LIMIT = 4032
# Renewal assumes each replacement token is at most this multiple of its current length,
# plus a fixed metadata allowance (JSON bytes).
RENEWAL_TOKEN_FACTOR = 2
RENEWAL_METADATA_BYTES = 256
ANSI_RGB = {
    "31": (255, 95, 87),
    "32": (48, 209, 88),
    "33": (255, 204, 0),
    "90": (152, 152, 152),
    "0": (230, 230, 230),
}


def grok_home() -> Path:
    if TEST_CONFIG is not None and TEST_CONFIG.get("grok_home"):
        return Path(TEST_CONFIG["grok_home"])
    home = os.environ.get("GROK_HOME")
    return Path(home) if home else Path.home() / ".grok"


def codex_home() -> Path:
    home = os.environ.get("CODEX_HOME")
    return Path(home) if home else Path.home() / ".codex"


def claude_home() -> Path:
    home = os.environ.get("CLAUDE_CONFIG_DIR")
    return Path(home) if home else Path.home() / ".claude"


TEST_CONFIG = None
TEST_CONFIG_PATH = None
REFRESH_REASON = "automatic"
REQUESTS: dict = {}  # per-provider outcome of this call's acquisition request
CACHE_ONLY = False
JOIN_AFTER = None
SELECTED_PROVIDER = "all"
OPERATION_END = None
ATTEMPT = {}
CLAUDE_ACTIVE_ACCOUNT = None
# Real (non-memoised) OS probes this run: evidence that each runs at most once.
OS_READS = {"ps": 0, "ps_env": 0, "keychain": 0, "desktop_observe": 0}
# One reader run lasts at most the Claude operation budget, so these per-run
# memos are never older than that. Only the Keychain memo is ever cleared.
OS_MEMO: dict = {}
OS_READS_FILE = None  # test mode only, set once the whole test config is validated
CALLER = "touchbar"  # "statusline" for terminal status lines (any non-slots format)
REQUEST_LOG_MAX_BYTES = 2_000_000
PACE_TARGET = {}  # provider -> the 30/60 s target this run's gate used
GROK_ACQUIRED = {}  # the sign-in binding this run acquired Grok for (read back after the stamp)
DESKTOP_PENDING = [False]  # a cache-only read saw a Desktop change it could not merge (lock busy)
# The app bundles this reader; the app and terminal status lines share this cache.
PRODUCTION_CACHE = Path.home() / "Library/Application Support/UsageTouchBar/cache"


def cache_file(name: str) -> Path:
    if TEST_CONFIG is not None:
        return Path(TEST_CONFIG["cache_dir"]) / name
    return PRODUCTION_CACHE / name


def load_stdin() -> dict:
    raw = sys.stdin.read()
    if not raw.strip():
        return {}
    try:
        data = json.loads(raw)
    except json.JSONDecodeError:
        return {}
    return data if isinstance(data, dict) else {}


def basename(path: str) -> str:
    path = path.rstrip("/")
    name = path.rsplit("/", 1)[-1] if path else ""
    return name or path or "?"


def fmt_cost(usd) -> str | None:
    if usd is None:
        return None
    try:
        val = float(usd)
    except (TypeError, ValueError):
        return None
    if val < 0.005:
        return None
    if val < 10:
        return f"${val:.2f}"
    return f"${val:.0f}"


def fmt_timer(started_ms) -> str | None:
    if started_ms is None:
        return None
    try:
        start = float(started_ms) / 1000.0
    except (TypeError, ValueError):
        return None
    elapsed = int(time.time() - start)
    if elapsed < 1:
        return None
    if elapsed < 60:
        return f"{elapsed}s"
    minutes, seconds = divmod(elapsed, 60)
    if minutes < 60:
        return f"{minutes}m{seconds:02d}s"
    hours, minutes = divmod(minutes, 60)
    return f"{hours}h{minutes:02d}m"


def parse_expiry(raw) -> datetime | None:
    if not isinstance(raw, str) or not raw:
        return None
    try:
        date = datetime.fromisoformat(raw.replace("Z", "+00:00"))
        return date if date.tzinfo is not None else None
    except (ValueError, OverflowError):
        return None

def valid_grok_token(token) -> bool:
    return isinstance(token, str) and bool(re.fullmatch(r"[!-~]+", token))


def grok_sign_in(home: Path) -> tuple[str | None, datetime | None]:
    if TEST_CONFIG is not None and not TEST_CONFIG.get("grok_home"):
        token = TEST_CONFIG.get("grok_token")
        return (token if valid_grok_token(token) else None), None
    path = home / "auth.json"
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError, RecursionError):
        return None, None
    if not isinstance(data, dict):
        return None, None
    best_token = None
    best_exp = None
    for entry in data.values():
        if not isinstance(entry, dict):
            continue
        token = entry.get("key")
        if not valid_grok_token(token):
            continue
        exp = parse_expiry(entry.get("expires_at"))
        if best_token is None:
            best_token, best_exp = token, exp
            continue
        if exp is None and best_exp is None:
            continue
        if exp is None:
            continue
        if best_exp is None or exp > best_exp:
            best_token, best_exp = token, exp
    return best_token, best_exp


def grok_token_eligible(expiry, *, terminal):
    grace = timedelta(hours=6) if terminal else timedelta()
    return expiry is None or expiry > datetime.now(timezone.utc) - grace


def parse_period_end(cfg: dict) -> datetime | None:
    period = cfg.get("currentPeriod") if isinstance(cfg.get("currentPeriod"), dict) else {}
    raw = period.get("end") or cfg.get("billingPeriodEnd")
    return parse_expiry(raw)


def usage_percent(cfg: dict, *, infer_empty_period: bool = True) -> float | None:
    pct = cfg.get("creditUsagePercent")
    if isinstance(pct, bool):
        return None
    if pct is None:
        products = cfg.get("productUsage")
        if isinstance(products, list) and products:
            total = 0.0
            found = False
            for row in products:
                if not isinstance(row, dict):
                    continue
                raw = row.get("usagePercent")
                if isinstance(raw, bool):
                    continue
                value = number(raw, None)
                if value is not None:
                    total += value
                    found = True
            if found:
                pct = total
    if pct is None:
        if infer_empty_period and parse_period_end(cfg) is not None:
            return 0.0
        return None
    value = number(pct, None)
    return max(0.0, min(100.0, value)) if value is not None else None


def grok_headers(token: str) -> dict:
    return {
        "Authorization": "Bearer " + token,
        "Accept": "application/json",
        "User-Agent": "grok-cli",
        "x-grok-client-version": "1.0.25",
        "X-XAI-Token-Auth": "xai-grok-cli",
    }


def fetch_json(url: str, token: str) -> dict | None:
    req = urllib.request.Request(url, headers=grok_headers(token))
    try:
        payload = request_json(req)
    except (urllib.error.URLError, urllib.error.HTTPError, TimeoutError, json.JSONDecodeError, ValueError, OSError):
        return None
    return payload if isinstance(payload, dict) else None


def unwrap_time(raw) -> datetime | None:
    if isinstance(raw, dict):
        raw = raw.get("end") or raw.get("at") or raw.get("date")
    return parse_expiry(raw) if isinstance(raw, str) else None


def cfg_of(payload: dict | None) -> dict:
    if not isinstance(payload, dict):
        return {}
    inner = payload.get("config")
    return inner if isinstance(inner, dict) else payload


def first_subscription(payload: dict | None) -> dict:
    if not isinstance(payload, dict):
        return {}
    rows = payload.get("subscriptions")
    if isinstance(rows, list):
        for row in rows:
            if isinstance(row, dict):
                return row
    row = payload.get("subscription")
    return row if isinstance(row, dict) else payload


def parse_account(subs_payload: dict | None) -> dict:
    sub = first_subscription(subs_payload)
    stripe = sub.get("stripe") if isinstance(sub.get("stripe"), dict) else {}
    offer = sub.get("activeOffer") if isinstance(sub.get("activeOffer"), dict) else {}
    trial = offer.get("freeTrial") if isinstance(offer.get("freeTrial"), dict) else {}
    trial_days = trial.get("trialDays")
    try:
        trial_days_n = int(trial_days) if trial_days is not None else 0
    except (TypeError, ValueError, OverflowError):
        trial_days_n = 0
    trial_end = (
        unwrap_time(offer.get("offerEnd"))
        or unwrap_time(sub.get("billingPeriodEnd"))
        or unwrap_time(stripe.get("currentPeriodEnd"))
    )
    trial_start = unwrap_time(offer.get("offerStart")) or unwrap_time(sub.get("billingPeriodStart"))
    is_trial = bool(trial) or trial_days_n > 0
    if not is_trial and trial_start and trial_end:
        span = (trial_end - trial_start).total_seconds()
        if 0 < span <= 4 * 86400:
            is_trial = True
    renew_at = unwrap_time(sub.get("billingPeriodEnd")) or unwrap_time(stripe.get("currentPeriodEnd"))
    return {
        "tier": sub.get("tier") if isinstance(sub.get("tier"), str) else None,
        "is_trial": is_trial,
        "trial_end": trial_end.isoformat() if (is_trial and trial_end) else None,
        "trial_start": trial_start.isoformat() if (is_trial and trial_start) else None,
        "renew_at": None if is_trial else (renew_at.isoformat() if renew_at else None),
    }


def grok_cache_path() -> Path:
    # Keep the existing Grok terminal cache and coordinate both readers on it.
    return cache_file("statusline-weekly.json")


def grok_percentage(raw):
    value = number(raw, None)
    return value if not isinstance(raw, bool) and value is not None and 0 <= value <= 100 else None


def grok_product_rows(items, percent_key="usagePercent"):
    """Per-product weekly shares in response order, names exactly as reported.
    Rows without a product name or a valid percentage are dropped."""
    if not isinstance(items, list):
        return None
    rows = []
    for item in items:
        if not isinstance(item, dict):
            continue
        product, percent = item.get("product"), grok_percentage(item.get(percent_key))
        if isinstance(product, str) and product and percent is not None:
            rows.append({"product": product, "percent": percent})
    return rows


def grok_products(snap, seven_day):
    """The Grok card's product shares: null unless this sign-in's reading for the
    current week carried a product list. No GrokBot row in that list means 0%."""
    rows = grok_product_rows(snap.get("product_usage"), "percent")
    end = parse_expiry(snap.get("period_end"))
    if rows is None or end is None or end <= datetime.now(timezone.utc):
        return None
    bot = next((row["percent"] for row in rows if row["product"] == "GrokBot"), 0.0)
    return {"rows": rows, "bot_percent": bot, "fetched_at": snap.get("seven_day_fetched_at"),
            "is_fresh": seven_day["is_fresh"]}


def grok_week_end(cfg):
    period = cfg.get("currentPeriod")
    if not isinstance(period, dict) or period.get("type") != "USAGE_PERIOD_TYPE_WEEKLY":
        return None
    end = parse_expiry(period.get("end"))
    now = datetime.now(timezone.utc)
    return end if end is not None and now < end <= now + timedelta(days=7) else None


def grok_credential_binding(token):
    # A changed sign-in invalidates data even if the new token belongs to the
    # same account. Persist only a digest of the high-entropy credential.
    return hashlib.sha256(token.encode()).hexdigest() if token else None


def fetch_grok_weekly(token, binding):
    path = grok_cache_path()
    started = time.time()
    request = urllib.request.Request(CREDITS_URL, headers=grok_headers(token))
    try:
        credits = request_json(request)
    except urllib.error.HTTPError as exc:
        note_http(exc)
        error = {401: "sign_in_expired", 403: "access_denied", 429: "rate_limited"}.get(exc.code, "usage_unavailable")
        server = retry_seconds(exc.headers.get("Retry-After") if exc.headers else None) if exc.code == 429 else 0
        record_fetch_error(path, error, server or (60 if exc.code == 429 else 120), started, server)
        exc.close()
        return None
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, ValueError, OSError) as exc:
        record_fetch_error(path, transport_outcome(exc), 60, started)
        return None

    acquired = time.time()
    cfg = cfg_of(credits)
    end = grok_week_end(cfg)
    percent = grok_percentage(cfg.get("creditUsagePercent")) if end is not None else None
    legacy_end = parse_period_end(cfg)
    legacy_percent = usage_percent(cfg)
    if legacy_percent is None and percent is None and end is None:
        record_fetch_error(path, "malformed_response", 60, started)
        return None

    source = "fixture" if TEST_CONFIG is not None else "grok_billing"
    valid = percent is not None and end.timestamp() > time.time()
    snapshot = {
        "credential_binding": binding,
        "terminal_percent": legacy_percent,
        "terminal_period_end": legacy_end.isoformat() if legacy_end else None,
        "percent": percent if valid else None,
        "period_end": end.isoformat() if end else None,
        "fetched_at": acquired,
        "reading_at": acquired,
        "partial": not valid,
        "source": source,
        "seven_day_fetched_at": acquired if valid else None,
        "seven_day_observed_at": acquired if valid else None,
        "seven_day_freshness_basis": "api_acquisition" if valid else "unknown",
        "seven_day_reading_source": source,
        "product_usage": grok_product_rows(cfg.get("productUsage")) if valid else None,
    }
    ATTEMPT["complete_acquisition"] = valid
    with cache_lock(path):
        previous = read_json(path) or {}
        if ("credential_binding" not in previous and grok_percentage(previous.get("percent")) is not None
                and usage_percent(cfg, infer_empty_period=False) is None):
            # Keep legacy terminal data until a reported measurement replaces it.
            # The app still withholds the unbound record.
            return previous
        if (not valid and end is not None and previous.get("credential_binding") == binding
                and parse_expiry(previous.get("period_end")) == end
                and grok_percentage(previous.get("percent")) is not None):
            # Retain the last measured aggregate for this account and week.
            # A partial response does not refresh its age or resurrect attribution.
            for field in ("percent", "fetched_at", "seven_day_fetched_at", "seven_day_observed_at",
                          "seven_day_freshness_basis", "seven_day_reading_source", "product_usage"):
                snapshot[field] = previous.get(field)
        write_cache(path, snapshot)
    return snapshot


def write_cache(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    # Each writer needs its own temporary file: the app and CLI run concurrently.
    tmp = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, prefix=path.name + ".", delete=False) as handle:
            tmp = Path(handle.name)
            json.dump(data, handle)
        tmp.replace(path)
    finally:
        if tmp is not None:
            tmp.unlink(missing_ok=True)


def cache_stamp() -> str:
    """Metadata of the cache files a card can come from (cards and their refresh meta, never
    locks, request logs or write_cache temp files): one `name inode size mtime_ns` line per file,
    sorted. The app compares it with its own lstat of the folder to skip re-reads after writes
    it has already applied; it never opens a file. Any mismatch only costs one extra re-read."""
    rows = []
    try:
        with os.scandir(cache_file("statusline-weekly.json").parent) as entries:
            for entry in entries:
                if not (entry.name.startswith("statusline-") and entry.name.endswith(".json")): continue
                try:
                    st = entry.stat(follow_symlinks=False)
                except FileNotFoundError:
                    continue
                rows.append(f"{entry.name} {st.st_ino} {st.st_size} {st.st_mtime_ns}")
    except FileNotFoundError:
        return ""
    return "\n".join(sorted(rows))


@contextmanager
def cache_lock(path: Path, *, blocking: bool = True):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(str(path) + ".lock", os.O_CREAT | os.O_RDWR, 0o600)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | (0 if blocking else fcntl.LOCK_NB))
        except BlockingIOError:
            yield False
            return
        yield True
    finally:
        os.close(fd)


def grok_terminal_account(token, binding) -> dict:
    if not SUBS_URL:
        return {}
    path = cache_file("statusline-grok-subscription.json")
    # App billing and terminal account metadata have different request budgets.
    # Only terminal output needs this call, even when it reuses an app reading.
    with cache_lock(path, blocking=False) as acquired:
        cached = read_json(path) or {}
        same_sign_in = cached.get("credential_binding") == binding
        account = cached.get("account", {}) if same_sign_in else {}
        if not acquired or (same_sign_in and time.time() - number(cached.get("checked_at")) < 60):
            return account if isinstance(account, dict) else {}
        payload = fetch_json(SUBS_URL, token)
        if payload is not None:
            account = parse_account(payload)
        write_cache(path, {"credential_binding": binding, "checked_at": time.time(), "account": account})
        return account if isinstance(account, dict) else {}


def grok_server_backoff(meta):
    # Retry-After may apply across credentials. Local failure state belongs
    # to the sign-in that produced it.
    return {key: meta[key] for key in ("server_retry_at", "server_retry_basis") if key in meta}


def grok_refresh_state(meta, cached, binding):
    # Older refresh files kept their binding on the usage snapshot.
    if meta.get("credential_binding", cached.get("credential_binding")) != binding:
        return grok_server_backoff(meta)
    return meta


def grok_weekly_snapshot(home: Path, *, terminal: bool = False, trigger: str = "state", acquire: bool = True) -> dict:
    """Grok's reading for this sign-in. `acquire=False` only reads it back (after the app's cache
    stamp), so the card the app gets is never older than the stamp it records."""
    token, expiry = grok_sign_in(home)
    binding = grok_credential_binding(token)
    if acquire:
        GROK_ACQUIRED["binding"] = binding
    elif "binding" in GROK_ACQUIRED:
        # The read-back judges a sign-in change against the sign-in this run acquired for.
        binding = GROK_ACQUIRED["binding"]
    eligible = token is not None and grok_token_eligible(expiry, terminal=terminal)
    path = grok_cache_path()
    cached = read_json(path) or {}
    unbound = "credential_binding" not in cached
    # Keep the old terminal cache cadence while an unbound reading is fresh.
    end = parse_expiry(cached.get("period_end"))
    fresh_legacy = (unbound and cached.get("percent") is not None and
                    time.time() - number(cached.get("fetched_at")) < 60 and
                    (end is None or end > datetime.now(timezone.utc)))

    def fetch():
        ATTEMPT["credential_source"] = "fixture" if TEST_CONFIG is not None else "grok_auth_file"
        return fetch_grok_weekly(token, binding)

    if not acquire:
        pass
    elif eligible and not (terminal and fresh_legacy and trigger != "refresh_interval"):
        cached = provider_snapshot("grok", fetch, credential_binding=binding) or {}
    elif not terminal:
        note_request("grok", False)

    if terminal and "credential_binding" not in cached:
        # Older terminal cache records can still render in the legacy statusline.
        return cached

    if not terminal:
        # Order this observation with app cache reads, using the same
        # snapshot that will be checked against the current sign-in.
        read_at = time.clock_gettime(time.CLOCK_MONOTONIC)
        cached = read_json(path) or {}
    current_token, current_expiry = grok_sign_in(home)
    current_binding = grok_credential_binding(current_token)
    if not current_token or not grok_token_eligible(current_expiry, terminal=terminal):
        if terminal:
            return {}
        note_request("grok", False)
        # An expired sign-in keeps the same sign-in's reading until its week ends; it is
        # shown as not fresh, with its age.
        period_end = parse_expiry(cached.get("period_end"))
        if (current_token and cached.get("credential_binding") == current_binding and
                cached.get("percent") is not None and
                period_end is not None and period_end > datetime.now(timezone.utc)):
            return {**cached, "read_at": read_at, "error": "sign_in_required", "sign_in_unavailable": True,
                    "sign_in_configured": True, "sign_in_changed": False}
        return {"error": "sign_in_required", "sign_in_changed": True, "sign_in_unavailable": True,
                "sign_in_configured": current_token is not None, "read_at": read_at}
    changed = current_binding != binding
    if changed and not terminal:
        note_request("grok", False)
    if (terminal and changed) or cached.get("credential_binding") != current_binding:
        return {} if terminal else {"credential_binding": current_binding, "sign_in_changed": True, "read_at": read_at}

    if terminal:
        account = grok_terminal_account(token, binding) if cached.get("terminal_percent") is not None else {}
        current_token, current_expiry = grok_sign_in(home)
        if current_token != token or not grok_token_eligible(current_expiry, terminal=True):
            return {}
        # Capture measured weekly provenance before substituting legacy fields.
        measured = (not cached.get("partial") and cached.get("percent") is not None
                    and cached.get("seven_day_fetched_at") is not None and cached.get("period_end") is not None)
        return {**cached, **account, "terminal_weekly": measured, "percent": cached.get("terminal_percent"),
                "period_end": cached.get("terminal_period_end")}
    return {**cached, "read_at": read_at, "sign_in_changed": changed}


def load_codex_auth() -> tuple[str, str] | None:
    if TEST_CONFIG is not None:
        auth = TEST_CONFIG.get("codex_auth")
        return (auth["access_token"], auth.get("account_id", "")) if auth else None
    path = codex_home() / "auth.json"
    try:
        data = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError):
        return None
    if not isinstance(data, dict):
        return None
    tokens = data.get("tokens")
    if not isinstance(tokens, dict):
        return None
    access = tokens.get("access_token")
    account = tokens.get("account_id")
    if not isinstance(access, str) or not access:
        return None
    if not isinstance(account, str):
        account = ""
    return access, account


def window_seconds(window: dict) -> int:
    raw = window.get("limit_window_seconds")
    seconds = number(raw, None)
    return int(seconds) if not isinstance(raw, bool) and seconds is not None and seconds.is_integer() else 0


def codex_windows(payload: dict) -> list[dict]:
    limits = payload.get("rate_limit")
    if not isinstance(limits, dict):
        return []
    windows: list[dict] = []
    for key in ("primary_window", "secondary_window"):
        window = limits.get(key)
        if isinstance(window, dict) and window.get("used_percent") is not None:
            windows.append(window)
    return windows


def split_codex_windows(payload: dict) -> tuple[dict | None, dict | None]:
    windows = codex_windows(payload)
    # The fixed display slots identify durations, not primary/secondary positions.
    five = next((window for window in windows if window_seconds(window) == 18000), None)
    weekly = next((window for window in windows if window_seconds(window) == 604800), None)
    return five, weekly


def codex_window_fields(window: dict | None) -> tuple[float | None, str | None]:
    if not isinstance(window, dict): return None, None
    pct = number(window.get("used_percent"), None)
    if pct is None or isinstance(window.get("used_percent"), bool) or not 0 <= pct <= 100: return None, None
    end = period_end_iso(window.get("reset_at"), window_seconds(window))
    return (pct, end) if end is not None else (None, None)


def record_fetch_error(path: Path, error: str, wait: int, started_at: float, server: int = 0) -> None:
    ATTEMPT.setdefault("outcome", error)
    # The fetch lock serializes provider metadata. Error reporting must not
    # block on the cache lock that may have exhausted this acquisition's budget.
    meta_path = path.with_name(path.name + ".refresh.json")
    meta = read_json(meta_path) or {}
    current = read_json(path) or {}
    if error == "rate_limited" and path.name == "statusline-claude-weekly.json":
        manual = REFRESH_REASON == "manual"
        # The card after this refusal reports the target this run's gate used.
        if "claude" in PACE_TARGET: meta["poll_interval_seconds"] = PACE_TARGET["claude"]
        tally_throttle(meta, manual)
        if manual and recovering(meta):
            # D22: a refused tap inside an episode does not raise the level, change the
            # learned hold or restart the long spacing; it breaks the success run and
            # keeps the next request at least the current pace away (the pace this
            # run's gate used).
            meta["recovery_successes"] = 0
            level = max(0, min(5, int(number(meta.get("rate_limit_failures"), 1))))
            wait = max(wait, recovery_spacing(level, PACE_TARGET.get("claude", pace_target(meta))))
        else:
            failures = min(5, max(0, int(number(meta.get("rate_limit_failures")))) + 1)
            meta["recovery_hold"] = recovery_hold(meta)  # marks the metadata as the learned pace's
            if meta.get("recovery_probe") is True:
                # The faster pace was refused before it proved itself: wait twice as many
                # successes before the next try (the learned limit, kept across episodes).
                meta["recovery_hold"] = min(120, 2 * recovery_hold(meta))
            meta.update(recovery_state="recovering", recovery_successes=0, rate_limit_failures=failures,
                        recovery_probe=False)
            wait = max(wait, recovery_spacing(failures))
    grok = path.name == "statusline-weekly.json"
    previous_retry = meta.get("retry_at") if grok else current.get("retry_at")
    if grok and current.get("credential_binding") == meta.get("credential_binding"):
        previous_retry = max(number(previous_retry), number(current.get("retry_at")))
    deadline = max(number(previous_retry), number(meta.get("server_retry_at")), time.time() + max(1, wait))
    meta["next_attempt_at"] = max(number(meta.get("next_attempt_at")), deadline)
    meta["current_failure"] = ATTEMPT["outcome"]
    # Only a real Retry-After > 0 is server authority. Reader-chosen spacing
    # stays in retry_at/recovery_next_at, which a manual refresh may bypass.
    if server > 0:
        meta.update(server_retry_at=max(number(meta.get("server_retry_at")), time.time() + server), server_retry_basis="retry_after")
    if grok:
        meta.update(error=error, error_at=time.time(), retry_at=deadline)
    write_cache(meta_path, meta)
    if grok: return
    with cache_lock(path, blocking=False) as acquired:
        if not acquired: return
        current = read_json(path) or {}
        current.update(error=error, error_at=time.time(), retry_at=max(number(current.get("retry_at")), deadline))
        write_cache(path, current)


def throttle_episodes(meta):
    """Normalized tally rows: known start or a pre-tally marker, non-negative counts."""
    rows = meta.get("throttle_episodes")
    clean = []
    for r in rows if isinstance(rows, list) else []:
        if not isinstance(r, dict): continue
        start, end = number(r.get("started_at"), None), number(r.get("ended_at"), None)
        if (start is None or start <= 0) and r.get("started_before_tally") is not True: continue
        row = {"refused": max(0, int(number(r.get("refused")))), "manual_refused": max(0, int(number(r.get("manual_refused"))))}
        if start and start > 0: row["started_at"] = start
        if r.get("started_before_tally") is True: row["started_before_tally"] = True
        if number(r.get("last_refused_at")) > 0: row["last_refused_at"] = number(r.get("last_refused_at"))
        # Rows from before the success count existed stay without one (unknown, not zero).
        if "successes" in r: row["successes"] = max(0, int(number(r.get("successes"))))
        if end and end > 0:
            row["ended_at"] = end
            if row.get("started_at") and end >= row["started_at"]: row["duration_seconds"] = round(end - row["started_at"], 1)
        clean.append(row)
    return clean[-100:]


def tally_throttle(meta, manual):
    """Durable Claude 429 record: one row per episode, last 100 kept (D22)."""
    rows = throttle_episodes(meta)
    if not rows or rows[-1].get("ended_at") is not None:
        row = {"started_at": time.time(), "refused": 0, "manual_refused": 0, "successes": 0}
        if recovering(meta): row["started_before_tally"] = True
        rows.append(row)
    row = rows[-1]
    row["refused"] = int(number(row.get("refused"))) + 1
    if manual: row["manual_refused"] = int(number(row.get("manual_refused"))) + 1
    row["last_refused_at"] = time.time()
    meta["throttle_episodes"] = rows[-100:]


def count_episode_success(meta):
    """A complete success inside an open episode: refusals alternating with
    successes point to a shared limit rather than our own spacing."""
    rows = throttle_episodes(meta)
    if rows and rows[-1].get("ended_at") is None:
        rows[-1]["successes"] = rows[-1].get("successes", 0) + 1
        meta["throttle_episodes"] = rows[-100:]


def close_throttle(meta):
    rows = throttle_episodes(meta)
    if not rows or rows[-1].get("ended_at") is not None:
        # Recovery that began before the tally (or its 429 rows) ends here: record it, start unknown.
        rows.append({"started_before_tally": True, "refused": 0, "manual_refused": 0})
    row = rows[-1]
    row["ended_at"] = time.time()
    if row.get("started_at") and row["ended_at"] >= row["started_at"]:
        row["duration_seconds"] = round(row["ended_at"] - row["started_at"], 1)
    meta["throttle_episodes"] = rows[-100:]


def retry_seconds(raw: str | None) -> int:
    """Seconds the server asked to wait: 0 when absent, zero, past or unparseable."""
    if not raw: return 0
    try:
        seconds = float(raw)
    except (TypeError, ValueError):
        try:
            seconds = parsedate_to_datetime(raw).timestamp() - time.time()
        except (TypeError, ValueError, OverflowError):
            return 0
    return max(0, math.ceil(seconds)) if math.isfinite(seconds) else 0


class NoTestRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class OperationBudget(TimeoutError):
    pass


@contextmanager
def bounded_operation(seconds):
    # Unix main-thread real-time timer bounds DNS/connect AND the entire body,
    # even a peer dripping bytes faster than a socket's inactivity timeout.
    def expired(signum, frame):
        raise OperationBudget("deadline")
    previous = signal.signal(signal.SIGALRM, expired)
    old = signal.setitimer(signal.ITIMER_REAL, max(.001, seconds))
    began = time.monotonic()
    try:
        yield
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)
        if old[0] > 0:
            signal.setitimer(signal.ITIMER_REAL, max(.001, old[0] - (time.monotonic() - began)), old[1])


def remaining_budget():
    return max(0, OPERATION_END - time.monotonic()) if OPERATION_END else 75


def request_json(req, timeout=FETCH_TIMEOUT_S):
    seconds = min(timeout, remaining_budget())
    if seconds <= 0: raise OperationBudget("operation budget")
    with bounded_operation(seconds):
        handlers = [NoTestRedirect]
        if TEST_CONFIG is not None:
            handlers.append(urllib.request.ProxyHandler({}))
        opener = urllib.request.build_opener(*handlers)
        with opener.open(req, timeout=seconds) as resp:
            ATTEMPT["http_status"] = resp.status
            raw = resp.read(65537)
            if len(raw) > 65536: raise ValueError("response size")
            try:
                data = json.loads(raw)
            except RecursionError as exc:
                raise ValueError("response nesting") from exc
            if not isinstance(data, dict): raise ValueError("response shape")
            return data


def transport_outcome(exc):
    reason = exc.reason if isinstance(exc, urllib.error.URLError) else exc
    if isinstance(reason, OperationBudget) and remaining_budget() <= .05: return "operation_timeout"
    if isinstance(reason, TimeoutError): return "transport_timeout"
    if isinstance(exc, (urllib.error.URLError, OSError)): return "network_error"
    return "malformed_response"


def note_http(exc):
    ATTEMPT["http_status"] = exc.code
    raw = exc.headers.get("Retry-After") if exc.headers else None
    # Only numeric or parseable HTTP-date input, never arbitrary server text.
    try:
        numeric = float(raw)
        if math.isfinite(numeric): ATTEMPT["retry_after"] = {"seconds": numeric}
    except (ValueError, TypeError):
        try: ATTEMPT["retry_after"] = {"date": parsedate_to_datetime(raw).timestamp()}
        except (ValueError, TypeError, OverflowError): pass


def fetch_codex_weekly(access: str, account: str) -> dict | None:
    started_at = time.time()
    path = cache_file("statusline-codex-weekly.json")
    headers = {
        "Authorization": "Bearer " + access,
        "Accept": "application/json",
        "User-Agent": "grok-cli",
    }
    if account:
        headers["ChatGPT-Account-Id"] = account
    req = urllib.request.Request(CODEX_USAGE_URL, headers=headers)
    try:
        payload = request_json(req)
    except urllib.error.HTTPError as exc:
        note_http(exc)
        error = {401: "sign_in_expired", 403: "access_denied", 429: "rate_limited"}.get(exc.code, "usage_unavailable")
        server = retry_seconds(exc.headers.get("Retry-After") if exc.headers else None) if exc.code == 429 else 0
        exc.close()
        if exc.code == 401:
            recovered = codex_app_server_windows(account)
            if recovered:
                return recovered
        record_fetch_error(path, error, (server or 60) if exc.code == 429 else 120, started_at, server)
        return None
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, ValueError, OSError) as exc:
        ATTEMPT["outcome"] = transport_outcome(exc)
        record_fetch_error(path, "network_error", 60, started_at)
        return None
    if not isinstance(payload, dict):
        record_fetch_error(path, "usage_unavailable", 60, started_at)
        return None
    five, weekly = split_codex_windows(payload)
    five_pct, five_end = codex_window_fields(five)
    week_pct, week_end = codex_window_fields(weekly)
    for kind, raw, percent in (("five_hour", five, five_pct), ("seven_day", weekly, week_pct)):
        if percent is None:
            ATTEMPT.setdefault("window_reasons", {})[kind] = "missing_window" if raw is None else "invalid_percent_or_reset"
    if five_pct is None and week_pct is None:
        record_fetch_error(path, "usage_unavailable", 60, started_at)
        return None
    plan = payload.get("plan_type")
    return {
        "percent": week_pct,
        "period_end": week_end,
        "five_hour_percent": five_pct,
        "five_hour_end": five_end,
        "fetched_at": time.time(),
        "plan": plan if isinstance(plan, str) else None,
        "active_account": account_binding(account),
    }


def native_codex():
    # Use the native client so argv[0] can distinguish this read from a user
    # starting a CLI session. An npm shim would launch a child named codex.
    from_path = shutil.which("codex")
    if from_path:
        command = Path(from_path).resolve()
        if command.suffix == ".js":
            triple = "aarch64-apple-darwin" if os.uname().machine == "arm64" else "x86_64-apple-darwin"
            package = "@openai/codex-darwin-" + ("arm64" if triple.startswith("aarch64") else "x64")
            command = command.parent.parent / "node_modules" / package / "vendor" / triple / "bin/codex"
        try:
            with command.open("rb") as stream:
                if stream.read(4) in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe"):
                    return command
        except OSError:
            pass
    bundled = Path("/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
    return bundled if bundled.is_file() else None


def codex_readonly_credential(access, account):
    # The managed client may proactively rotate near expiry. This integration
    # only reads, so require a current token for the same workspace with room
    # well beyond the client's refresh window.
    try:
        payload = access.split(".")[1]
        claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
        return (isinstance(claims, dict) and number(claims.get("exp")) > time.time() + 3600
                and (claims.get("https://api.openai.com/auth") or {}).get("chatgpt_account_id") == account)
    except (IndexError, AttributeError, ValueError):
        return False


def codex_readonly_auth(access, account):
    stored = read_json(codex_home() / "auth.json") or {}
    tokens = stored.get("tokens")
    if stored.get("auth_mode") != "chatgpt" or not isinstance(tokens, dict):
        return None
    if tokens.get("access_token") != access or tokens.get("account_id") != account:
        return None
    id_token = tokens.get("id_token")
    last_refresh = stored.get("last_refresh")
    if not isinstance(id_token, str) or not id_token or not codex_readonly_credential(access, account):
        return None
    if not isinstance(last_refresh, str) or parse_expiry(last_refresh) is None:
        return None
    # Pass only the current access grant and account metadata to the temporary
    # file store. The isolated server cannot renew the real Codex sign-in.
    return {"auth_mode": "chatgpt", "last_refresh": last_refresh, "tokens": {
        "access_token": access, "id_token": id_token, "account_id": account, "refresh_token": "",
    }}


def read_codex_app_server(command, account, *, env=None):
    budget = min(8, remaining_budget() - .5)
    if budget <= 0:
        return None
    proc = subprocess.Popen(["usage-touchbar-rate-limits", "app-server", "--stdio",
                             "-c", 'cli_auth_credentials_store="file"',
                             "-c", 'chatgpt_base_url="https://chatgpt.com/backend-api"',
                             "-c", "analytics.enabled=false"],
                            executable=command, cwd="/", env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL)
    try:
        with bounded_operation(budget):
            def rpc(method, request_id=None, params=None):
                request = {"method": method}
                if request_id is not None:
                    request["id"] = request_id
                if params is not None:
                    request["params"] = params
                proc.stdin.write(json.dumps(request).encode() + b"\n")
                proc.stdin.flush()
                if request_id is None:
                    return None
                for _ in range(64):
                    line = proc.stdout.readline(65537)
                    if not line or len(line) > 65536:
                        break
                    response = json.loads(line)
                    if isinstance(response, dict) and response.get("id") == request_id and "method" not in response:
                        return response.get("result")
                return None

            if not isinstance(rpc("initialize", 1, {"clientInfo": {"name": "usage_touchbar", "version": "1"}}), dict):
                return None
            rpc("initialized")
            active = rpc("account/read", 2, {"refreshToken": False})
            profile = active.get("account") if isinstance(active, dict) else None
            if not isinstance(profile, dict) or profile.get("type") != "chatgpt":
                return None
            result = rpc("account/rateLimits/read", 3, {"excludeResetCreditDetails": True})
            acquired = time.time()
            if not isinstance(result, dict) or result.get("accountId") != account:
                return None
            buckets = result.get("rateLimitsByLimitId")
            bucket = buckets.get("codex") if isinstance(buckets, dict) else result.get("rateLimits")
            if not isinstance(bucket, dict) or bucket.get("limitId") not in (None, "codex"):
                return None
            windows = {}
            for key in ("primary", "secondary"):
                row = bucket.get(key)
                if isinstance(row, dict) and type(row.get("windowDurationMins")) is int:
                    duration = row["windowDurationMins"]
                    if duration in windows:
                        return None
                    windows[duration] = codex_window_fields({"used_percent": row.get("usedPercent"), "reset_at": row.get("resetsAt"), "limit_window_seconds": duration * 60})
            five, five_end = windows.get(300, (None, None))
            week, week_end = windows.get(10080, (None, None))
            if five is None or week is None:
                return None
            return {"five_hour_percent": five, "five_hour_end": five_end, "percent": week,
                    "period_end": week_end, "fetched_at": acquired, "active_account": account_binding(account),
                    "source": "codex_app_server"}
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=.2)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        with suppress(OSError):
            proc.stdin.close()
        proc.stdout.close()


def codex_app_server_windows(account):
    if not account:
        return None
    current = load_codex_auth()
    if not current or current[1] != account:
        return None
    try:
        if TEST_CONFIG is not None:
            command = TEST_CONFIG.get("codex_app_server")
            if not command:
                return None
            result = read_codex_app_server(command, account)
        else:
            auth = codex_readonly_auth(*current)
            command = native_codex() if auth else None
            if not command:
                return None
            with tempfile.TemporaryDirectory(prefix="usage-touchbar-codex-") as runtime:
                write_cache(Path(runtime) / "auth.json", auth)
                env = {"CODEX_HOME": runtime, "PATH": os.defpath, "TMPDIR": runtime}
                result = read_codex_app_server(command, account, env=env)
    except (OSError, ValueError, RecursionError) as error:
        ATTEMPT["app_server_outcome"] = "app_server_timeout" if isinstance(error, TimeoutError) else "app_server_failed"
        return None
    if result and load_codex_auth() == current:
        ATTEMPT["app_server_outcome"] = "account_matched"
        return result
    ATTEMPT["app_server_outcome"] = "unverified_account_or_windows"
    return None


WINDOW_DURATION = {"five_hour": 5 * 3600, "seven_day": 7 * 86400}
ACQUISITION_BASES = {"api_acquisition", "desktop_acquisition", "app_server_acquisition"}


def account_binding(*identifiers):
    if not all(isinstance(value, str) and value for value in identifiers):
        return None
    return hashlib.sha256("\0".join(identifiers).encode()).hexdigest()


def window_keys(window, pct_key, end_key):
    return (pct_key, end_key, *(window + "_" + suffix for suffix in (
        "fetched_at", "observed_at", "freshness_basis", "reading_source", "account", "reset_acquired_at",
    )))


WINDOW_FIELDS = (("seven_day", "percent", "period_end"), ("five_hour", "five_hour_percent", "five_hour_end"))


def number(raw, default=0.0):
    try:
        n = float(raw)
        return n if math.isfinite(n) else default
    except (ValueError, TypeError, OverflowError): return default


def within_horizon(snap, window, end, now):
    acquired = number(snap.get(window + "_fetched_at"))
    reference = acquired if 0 < acquired <= now else now
    return end is None or end.timestamp() <= reference + WINDOW_DURATION[window] + 1


def window_fresh(snap, window, limit, now=None):
    """A measured, unexpired window at most `limit` seconds old."""
    now = time.time() if now is None else now
    _, pct_key, end_key = next(row for row in WINDOW_FIELDS if row[0] == window)
    stamp = number(snap.get(window + "_fetched_at"))
    end = parse_expiry(snap.get(end_key))
    pct = number(snap.get(pct_key), None)
    return (pct is not None and not isinstance(snap.get(pct_key), bool) and 0 <= pct <= 100 and isinstance(snap.get(window + "_freshness_basis"), str)
            and snap[window + "_freshness_basis"] in ACQUISITION_BASES
            and within_horizon(snap, window, end, now)
            and stamp > 0 and 0 <= now - stamp <= limit
            and (end.timestamp() > now if end is not None else snap.get(window + "_freshness_basis") == "desktop_acquisition"))


def poll_interval(snap, meta=None, *, provider=None):
    meta = meta or {}
    now = time.time()
    known = []
    high = False
    windows = WINDOW_FIELDS[:1] if provider == "grok" else WINDOW_FIELDS
    for window, pct_key, _ in windows:
        fresh = window_fresh(snap, window, pace_target(meta) + 5, now)
        known.append(fresh)
        if fresh and number(snap.get(pct_key)) >= (88 if window == "five_hour" else 97): high = True
    if high: return 30
    if all(known): return 60
    return pace_target(meta)


def pace_target(meta):
    """The last chosen target (30 s near limits, else 60 s); the throttle spaces from it."""
    return 30 if meta.get("poll_interval_seconds") == 30 else 60


def fresh_limit(pace):
    """Fresh means as new as the allowed pace, never older than the 5-minute target."""
    return min(pace + 5, 300)


def desktop_sample_defers(snap, window, end_key, now):
    """A Desktop sample stands in for a poll only while it is under 60 s old,
    bound to the active account, and its window's reset is already known."""
    stamp = number(snap.get(window + "_fetched_at"))
    account = snap.get("active_account")
    end = parse_expiry(snap.get(end_key))
    return (snap.get(window + "_freshness_basis") == "desktop_acquisition" and 0 < stamp <= now and now - stamp < 60
            and isinstance(account, str) and account and snap.get(window + "_account") == account
            and end is not None and end.timestamp() > now)


def provider_deadline(snap, meta, interval):
    # Budget covers automatic callers even with partial/unknown native windows.
    due = number(meta.get("next_attempt_at"))
    now = time.time()
    valid = [number(snap.get(w + "_fetched_at")) for w, _, _ in WINDOW_FIELDS
             if snap.get(w + "_freshness_basis") in ("api_acquisition", "app_server_acquisition")
             and 0 < number(snap.get(w + "_fetched_at")) <= now]
    desktop = [number(snap.get(w + "_fetched_at")) for w, _, e in WINDOW_FIELDS if desktop_sample_defers(snap, w, e, now)]
    has_error = bool(snap.get("error") or meta.get("current_failure"))
    if valid and not has_error:
        due = max(due, min(valid) + interval)
    if desktop and not has_error:
        # A fresh Desktop sample only ever extends the deadline.
        due = max(due, min(desktop) + interval)
    if not has_error and any(number(snap.get("fetched_at")) < end.timestamp() <= now for _, _, e in WINDOW_FIELDS if (end := parse_expiry(snap.get(e))) is not None):
        # A reset invalidates the normal freshness deadline, never a backoff.
        due = min(due, now)
    return max(due, number(snap.get("retry_at")), number(meta.get("server_retry_at")), number(meta.get("recovery_next_at")))


def merge_acquisition(path, fresh, started, still_bound=None):
    """Merge a fetched snapshot under the cache lock. `still_bound`, when given,
    runs under that lock; a false answer merges nothing and returns None."""
    with cache_lock(path):
        if still_bound is not None and not still_bound():
            return None
        current = read_json(path) or {}
        binding = fresh.get("active_account")
        for window, pct_key, end_key in WINDOW_FIELDS:
            keys = window_keys(window, pct_key, end_key)
            previous = current.get(window + "_account")
            if binding and previous and binding != previous:
                for key in keys: current.pop(key, None)
            if fresh.get(pct_key) is None:
                continue
            # An unverified terminal receipt has no acquisition timestamp. Retain
            # the existing race protection only for unbound legacy observations.
            if (not binding and not previous
                    and current.get(window + "_reading_source") == "claude_native"
                    and number(current.get(window + "_observed_at")) >= started):
                continue
            if number(fresh.get(window + "_fetched_at")) < number(current.get(window + "_fetched_at")) <= time.time():
                continue
            for key in keys:
                current[key] = fresh.get(key)
        current.update({k: v for k, v in fresh.items() if k in (
            "source", "credential_source", "plan", "fetched_at", "active_account",
        )})
        for key in ("error", "error_at", "retry_at"):
            current.pop(key, None)
        write_cache(path, current)
    return current


def recovering(meta):
    return meta.get("recovery_state") == "recovering" or number(meta.get("rate_limit_failures")) > 0


def normalize_recovery(meta, cached):
    meta = dict(meta)
    # Metadata written before the learned pace has no hold; its deadlines used the old spacing.
    legacy = "recovery_hold" not in meta
    if not legacy: meta["recovery_hold"] = recovery_hold(meta)
    active = (cached.get("error") == "rate_limited" or recovering(meta)
              or meta.get("recovery_state") not in (None, "normal")
              or ("rate_limit_failures" in meta and meta["rate_limit_failures"] != 0))
    if not active: return meta
    level = meta.get("rate_limit_failures", 1)
    if type(level) is not int or not 0 <= level <= 5: level = 5
    successes = meta.get("recovery_successes", 0)
    # A level is left after `hold` (at most 120) successes; anything larger is malformed.
    if type(successes) is not int or not 0 <= successes <= 120: successes = 0
    meta.update(recovery_state="recovering", rate_limit_failures=level, recovery_successes=successes,
                recovery_hold=recovery_hold(meta), recovery_probe=meta.get("recovery_probe") is True)
    # Reconstruct from real persisted evidence, never from each cache read's time.
    # A refusal's own deadline is already set; one recorded under the earlier ladder still waits
    # the current spacing.
    refused = [number(a.get("completed_at")) for a in recorded_attempts(meta) if a.get("http_status") == 429] if legacy else []
    evidence = max([number(cached.get("error_at")), number(cached.get("fetched_at"))] + refused)
    if cached.get("error") != "rate_limited" or legacy:
        meta["recovery_next_at"] = max(number(meta.get("recovery_next_at")), evidence + recovery_spacing(level, pace_target(meta)))
    return meta


def recovery_hold(meta):
    """Successes a recovery level must see before the reader tries the next faster one:
    10 to 120, doubled by a refused try and halved by one that holds (D19)."""
    hold = meta.get("recovery_hold", 10)
    return hold if type(hold) is int and 10 <= hold <= 120 else 10


def recovery_spacing(level, target=60):
    # Level 0 is the normal target (proving itself while still recovering); every
    # level above it is really slower: 120/240/480/900/900 s.
    return target if level <= 0 else min(900, 60 * 2 ** level)


def recovery_interval(meta, target=60):
    return recovery_spacing(max(0, min(5, int(number(meta.get("rate_limit_failures"), 1)))), target)


def recorded_attempts(meta):
    history = meta.get("attempts")
    return [attempt for attempt in history if isinstance(attempt, dict)] if isinstance(history, list) else []


def trusted_server_retry(meta):
    """Rebuild a server_retry_at the pre-2026-10-17 reader wrote from its own spacing.

    This reader marks real deadlines with server_retry_basis. An unmarked one is
    legacy: keep only what the latest HTTP 429's recorded Retry-After asked for.
    """
    if "server_retry_at" not in meta or meta.get("server_retry_basis") == "retry_after": return meta
    limited = [attempt for attempt in recorded_attempts(meta) if attempt.get("http_status") == 429]
    if not limited: return meta
    asked = limited[-1].get("retry_after")
    asked = asked if isinstance(asked, dict) else {}
    until = (number(limited[-1].get("completed_at")) + number(asked.get("seconds")) if "seconds" in asked
             else number(asked.get("date")))
    meta = dict(meta)
    if until > time.time(): meta.update(server_retry_at=until, server_retry_basis="retry_after")
    else: meta.pop("server_retry_at", None)
    return meta


def last_attempt_start(meta):
    # Latest start or finish, so the tap floor never starts before a refusal ended (D22).
    history = [max(number(a.get("started_at")), number(a.get("completed_at"))) for a in recorded_attempts(meta)]
    return max([number(meta.get("last_attempt_started_at"))] + history)


def log_request(name, attempted, meta=None, snap=None, deferred_by=None, deferred_until=None):
    """Bounded, non-secret request history for diagnosing throttling (D6).

    The Touch Bar logs every call (attempt or deferral), so the log also shows
    when the strip was active and how old each reading was; terminal status
    lines render often and log attempts only. Never tokens, accounts or bodies.
    """
    if CACHE_ONLY or (CALLER != "touchbar" and not attempted): return
    try:
        now = time.time()
        meta, snap = meta or {}, snap or {}
        row = {"t": round(now, 3), "caller": CALLER, "reason": REFRESH_REASON, "attempted": attempted}
        if not attempted:
            row["deferred_by"] = deferred_by
            row["deferred_until"] = round(number(deferred_until), 3) if deferred_until else None
        else:
            asked = ATTEMPT.get("retry_after") or {}
            retry = (number(asked.get("seconds"), None) if "seconds" in asked
                     else number(asked.get("date")) - number(ATTEMPT.get("completed_at"), now) if "date" in asked else None)
            row.update(outcome=ATTEMPT.get("outcome"), http_status=ATTEMPT.get("http_status"),
                       credential_source=ATTEMPT.get("credential_source"),
                       retry_after_s=round(retry, 1) if retry is not None else None,
                       elapsed_s=round(number(ATTEMPT.get("elapsed_seconds")), 2),
                       # When the Touch Bar calls next: explains quiet stretches during backoff.
                       next_attempt_at=round(number(ATTEMPT.get("next_attempt_at")), 3) or None)
            if name == "claude" and TEST_CONFIG is None:
                row["desktop_code_running"] = bool(desktop_code_pids())
            if name == "claude":
                row["os_reads"] = dict(OS_READS)  # non-secret probe counts for this run
        if name == "claude":
            row["level"] = int(number(meta.get("rate_limit_failures")))
            row["recovery_state"] = "recovering" if recovering(meta) else "normal"
            row["hold"] = recovery_hold(meta)
            row["probe"] = meta.get("recovery_probe") is True
        server = number(meta.get("server_retry_at"))
        row["server_retry_until"] = round(server, 3) if server > now else None
        for window, _, _ in WINDOW_FIELDS:
            fetched = number(snap.get(window + "_fetched_at"))
            row[window + "_age_s"] = (round(now - fetched, 1) if snap.get(window + "_freshness_basis") == "api_acquisition"
                                      and 0 < fetched <= now else None)
        path = cache_file("statusline-" + name + "-requests.jsonl")
        path.parent.mkdir(parents=True, exist_ok=True)
        # Appends share the rotation lock and rotation takes it exclusively, so no
        # writer holds a descriptor to a file being renamed or replaced.
        lock = os.open(str(path) + ".rotate.lock", os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock, fcntl.LOCK_SH)
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
            try:
                os.write(fd, (json.dumps(row, separators=(",", ":")) + "\n").encode())  # one small append per call
            finally:
                os.close(fd)
            limit = int(number((TEST_CONFIG or {}).get("request_log_max_bytes"), REQUEST_LOG_MAX_BYTES))
            if path.stat().st_size > limit:
                fcntl.flock(lock, fcntl.LOCK_UN)
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    return  # another writer is busy; a later call rotates
                if path.stat().st_size > limit:
                    os.replace(path, path.with_name(path.name + ".1"))  # keep one older file
        finally:
            os.close(lock)
    except Exception:
        pass  # diagnostics never fail a reading


def note_request(name, attempted, deferred_by=None, deferred_until=None):
    REQUESTS[name] = {"reason": "cache-only" if CACHE_ONLY else REFRESH_REASON, "attempted": attempted,
                      "deferred_by": deferred_by, "deferred_until": deferred_until}


def run_account_view(name, snap):
    """Claude's deadline judges Desktop samples against this run's active account."""
    return {**snap, "active_account": CLAUDE_ACTIVE_ACCOUNT} if name == "claude" else snap


def provider_snapshot(name: str, fetch, *, credential_binding: str | None = None) -> dict | None:
    global OPERATION_END, ATTEMPT
    path = grok_cache_path() if name == "grok" else cache_file("statusline-" + name + "-weekly.json")
    note_request(name, False)
    if name == "claude" and CACHE_ONLY:
        observe_desktop_if_changed(path)
    elif name == "claude":
        observe_desktop(path)
    if CACHE_ONLY:
        return read_json(path)
    with cache_lock(path.with_name(path.name + ".fetch"), blocking=False) as acquired:
        if not acquired:
            note_request(name, False, "fetch_in_progress")
            cached = read_json(path)
            log_request(name, False, read_json(path.with_name(path.name + ".refresh.json")), cached, "fetch_in_progress")
            return cached
        cached = read_json(path) or {}
        meta_path = path.with_name(path.name + ".refresh.json")
        meta = trusted_server_retry(read_json(meta_path) or {})
        # Recheck under the same lock as acquisition so a completion racing a
        # manual tap never starts a second request after the floor expires.
        if REFRESH_REASON == "manual" and JOIN_AFTER is not None:
            attempts = recorded_attempts(meta)
            if attempts and number(attempts[-1].get("completed_at")) > JOIN_AFTER:
                return cached
        # A replacement sign-in gets its own local budget. Keep the actual
        # snapshot until an acquisition succeeds, including unbound TUI data.
        raw_cached = cached
        if name == "grok":
            meta = grok_refresh_state(meta, cached, credential_binding)
            if cached.get("credential_binding") != credential_binding:
                cached = {}
        if name == "claude": meta = normalize_recovery(meta, cached)
        now = time.time()
        interval = poll_interval(cached, meta, provider=name)
        PACE_TARGET[name] = interval
        error = cached.get("error") or meta.get("current_failure")
        server = number(meta.get("server_retry_at"))
        if REFRESH_REASON == "manual":
            # Manual honours real server backoff and a floor since the last
            # attempt: the current learned pace while Claude recovers, 60 s while
            # failing; it bypasses the reader's own spacing. Healthy keeps the 5 s gate.
            if name == "claude" and recovering(meta):
                floor = last_attempt_start(meta) + recovery_interval(meta, interval)
            elif error:
                floor = last_attempt_start(meta) + 60
            else:
                floor = number(meta.get("next_manual_at"))
            deadline = max(server, floor)
            deferred_by = "server_retry" if server >= floor else "manual_floor"
        else:
            hard = max(number(cached.get("retry_at")), server, number(meta.get("recovery_next_at")))
            deadline = max(hard, provider_deadline(run_account_view(name, cached), meta, interval))
            deferred_by = "server_retry" if server >= deadline else None
        if now < deadline:
            note_request(name, False, deferred_by, deadline)
            log_request(name, False, meta, cached, deferred_by, deadline)
            return raw_cached or None
        note_request(name, True)
        meta["last_attempt_started_at"] = now
        meta["next_attempt_at"] = now + (30 if error else 5)
        if name == "grok": meta["credential_binding"] = credential_binding
        if REFRESH_REASON == "manual": meta["next_manual_at"] = now + 5
        write_cache(meta_path, meta)
        began = time.monotonic()
        budget = 75 if name == "claude" else 10.5
        OPERATION_END = began + budget
        ATTEMPT = {"started_at": now}
        try:
            with bounded_operation(budget): fresh = fetch()
        except OperationBudget:
            ATTEMPT["outcome"] = "operation_timeout"
            record_fetch_error(path, "budget_timeout", 60, now)
            fresh = None
        finally:
            OPERATION_END = None
        if name == "claude" and not fresh:
            observe_desktop(path)
        raw_current = read_json(path) or {}
        current = raw_current
        if name == "grok" and raw_current.get("credential_binding") != credential_binding:
            current = {}
        meta = read_json(meta_path) or meta
        if name == "claude": meta = normalize_recovery(meta, current)
        if fresh:
            interval = poll_interval(current, meta, provider=name)
            meta["poll_interval_seconds"] = interval
            meta["next_attempt_at"] = time.time() + interval
            complete = ATTEMPT.get("complete_acquisition", False)
            if name == "claude" and recovering(meta):
                # Learned pace (D19): a level holds for `hold` complete successes, then the
                # reader tries one level faster (a probe; 900→480→240→120→target). A probe
                # that also holds halves `hold`; exit needs the target to hold. `hold` stays.
                level = meta.get("rate_limit_failures", 1)
                hold = recovery_hold(meta)
                probe = meta.get("recovery_probe") is True
                successes = meta.get("recovery_successes", 0) + 1 if complete else 0
                leave = False
                if complete:
                    count_episode_success(meta)
                    if successes >= hold:
                        if probe: hold, probe = max(10, hold // 2), False
                        # Only a step to a faster pace is a probe (levels 4 and 5 are both 900 s).
                        if level > 0: level, successes, probe = level - 1, 0, recovery_spacing(level - 1) < recovery_spacing(level)
                        else: leave = True
                meta.update(rate_limit_failures=level, recovery_successes=successes, recovery_hold=hold, recovery_probe=probe)
                if leave:
                    for k in ("rate_limit_failures", "recovery_next_at", "recovery_successes", "recovery_state", "recovery_probe"): meta.pop(k, None)
                    close_throttle(meta)
                else:
                    meta["recovery_state"] = "recovering"
                    meta["recovery_next_at"] = time.time() + recovery_interval(meta, interval)
                    meta["next_attempt_at"] = max(meta["next_attempt_at"], meta["recovery_next_at"])
            elif name != "claude": meta.pop("rate_limit_failures", None)
            if name == "grok":
                for key in ("error", "error_at", "retry_at"): meta.pop(key, None)
            if number(meta.get("server_retry_at")) <= time.time():
                for k in ("server_retry_at", "server_retry_basis"): meta.pop(k, None)
            ATTEMPT["outcome"] = "success" if complete else "partial_response"
            if complete:
                meta.pop("current_failure", None)
            else:
                meta["current_failure"] = "partial_response"
                meta["last_failure"] = {"outcome": "partial_response", "at": time.time()}
        else:
            if name == "claude" and recovering(meta):
                meta["recovery_successes"] = 0
                meta["recovery_next_at"] = max(number(meta.get("recovery_next_at")), number(current.get("retry_at")))
            meta["next_attempt_at"] = max(number(meta.get("next_attempt_at")), number(current.get("retry_at")), number(meta.get("recovery_next_at")))
            meta["current_failure"] = ATTEMPT.get("outcome", current.get("error") or "unusable_response")
            meta["last_failure"] = {"outcome": meta["current_failure"], "at": time.time()}
        ATTEMPT.update(completed_at=time.time(), elapsed_seconds=time.monotonic()-began,
                       outcome=ATTEMPT.get("outcome", "unusable_response"),
                       credential_source=ATTEMPT.get("credential_source", "unavailable"),
                       next_attempt_at=provider_deadline(run_account_view(name, current), meta, interval),
                       recovery_state="recovering" if name == "claude" and recovering(meta) else "normal")
        history = meta.get("attempts")
        meta["attempts"] = (history if isinstance(history, list) else [])[-19:] + [ATTEMPT]
        write_cache(meta_path, meta)
        log_request(name, True, meta, current)
        return raw_current or None

def codex_weekly_snapshot(home: Path, trigger: str) -> dict | None:
    def fetch():
        path = cache_file("statusline-codex-weekly.json")
        started = time.time()
        auth = load_codex_auth()
        if not auth:
            record_fetch_error(path, "sign_in_required", 120, started)
            return None
        ATTEMPT["credential_source"] = "fixture" if TEST_CONFIG is not None else "codex_auth_file"
        fresh = fetch_codex_weekly(*auth)
        if fresh:
            source = fresh.setdefault("source", "usage_api")
            basis = "app_server_acquisition" if source == "codex_app_server" else "api_acquisition"
            for window, pct_key, _ in WINDOW_FIELDS:
                if fresh.get(pct_key) is not None:
                    fresh.update({window + "_fetched_at": fresh["fetched_at"], window + "_observed_at": fresh["fetched_at"],
                                  window + "_freshness_basis": basis, window + "_reading_source": source,
                                  window + "_account": fresh.get("active_account"), window + "_reset_acquired_at": fresh["fetched_at"]})
            ATTEMPT["complete_acquisition"] = all(window_fresh(fresh, w, 65) for w, _, _ in WINDOW_FIELDS)
            return merge_acquisition(path, fresh, started)
        return None
    return provider_snapshot("codex", fetch)

def read_json(path: Path) -> dict | None:
    try:
        data = json.loads(path.read_text())
    except (OSError, ValueError, RecursionError):
        return None
    return data if isinstance(data, dict) else None


def claude_file_oauth() -> dict | None:
    oauth = (read_json(claude_home() / ".credentials.json") or {}).get("claudeAiOauth")
    return oauth if isinstance(oauth, dict) else None


def claude_keychain_blob(*, fresh: bool = False) -> dict | None:
    """The terminal sign-in, read once per run unless its keychain file changes.
    `fresh` re-reads it: renewal must see a token another process renewed
    under the refresh lock."""
    stamp = keychain_stamp()
    memo = OS_MEMO.get("keychain")
    if fresh or memo is None or memo[0] != stamp:
        # A changed keychain file can mean another sign-in: read it again.
        memo = OS_MEMO["keychain"] = (stamp, read_keychain_blob())
    blob = memo[1]
    return json.loads(json.dumps(blob)) if blob is not None else None


def read_keychain_blob() -> dict | None:
    if TEST_CONFIG is not None:
        store = TEST_CONFIG.get("claude_store_file")
        if not store:
            return None
        OS_READS["keychain"] += 1
        return read_json(Path(store))
    OS_READS["keychain"] += 1
    try:
        raw = subprocess.check_output(
            ["security", "find-generic-password", "-s", CLAUDE_KEYCHAIN_SERVICE, "-w"],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=1,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    try:
        data = json.loads(raw)
    except json.JSONDecodeError:
        return None
    return data if isinstance(data, dict) else None


@lru_cache(maxsize=1)
def mac_code_signing():
    frameworks = "/System/Library/Frameworks"
    cf = CDLL(frameworks + "/CoreFoundation.framework/CoreFoundation")
    security = CDLL(frameworks + "/Security.framework/Security")
    pointer = POINTER(c_void_p)
    for function, result, arguments in (
        (cf.CFNumberCreate, c_void_p, (c_void_p, c_long, c_void_p)),
        (cf.CFDictionaryCreate, c_void_p, (c_void_p, pointer, pointer, c_long, c_void_p, c_void_p)),
        (cf.CFStringCreateWithCString, c_void_p, (c_void_p, c_char_p, c_uint32)),
        (cf.CFRelease, None, (c_void_p,)),
        (security.SecRequirementCreateWithString, c_int32, (c_void_p, c_uint32, pointer)),
        (security.SecCodeCopyGuestWithAttributes, c_int32, (c_void_p, c_void_p, c_uint32, pointer)),
        (security.SecCodeCheckValidity, c_int32, (c_void_p, c_uint32, c_void_p)),
    ):
        function.restype = result
        function.argtypes = arguments
    return cf, security


def signed_claude_process(pid, identifier):
    # Evaluate the running process's signature. A full static bundle scan
    # can exceed the app's cache-only reader deadline with several sessions.
    requirement = (f'anchor apple generic and identifier "{identifier}" '
                   'and certificate leaf[subject.OU] = "Q6L2SF6YDW"')
    try:
        cf, security = mac_code_signing()
        pid_key = c_void_p.in_dll(security, "kSecGuestAttributePid")
    except (OSError, AttributeError, ValueError):
        return False
    number = cf.CFNumberCreate(None, 3, byref(c_int32(pid)))  # kCFNumberSInt32Type
    expression = cf.CFStringCreateWithCString(None, requirement.encode(), 0x08000100)  # kCFStringEncodingUTF8
    attributes = None
    code = c_void_p()
    rule = c_void_p()
    try:
        if not number or not expression:
            return False
        attributes = cf.CFDictionaryCreate(None, (c_void_p * 1)(pid_key.value),
                                           (c_void_p * 1)(number), 1, None, None)
        return bool(attributes
                    and security.SecCodeCopyGuestWithAttributes(None, attributes, 0, byref(code)) == 0
                    and security.SecRequirementCreateWithString(expression, 0, byref(rule)) == 0
                    and security.SecCodeCheckValidity(code, 0, rule) == 0)
    finally:
        for reference in (rule.value, code.value, attributes, expression, number):
            if reference:
                cf.CFRelease(reference)


def desktop_code_pids() -> list[int]:
    """This user's processes running desktop Claude's bundled Claude Code (one scan per run)."""
    if "pids" not in OS_MEMO:
        OS_MEMO["pids"] = scan_desktop_code_pids()
    return list(OS_MEMO["pids"])


def scan_desktop_code_pids() -> list[int]:
    OS_READS["ps"] += 1
    root = str(Path.home() / "Library/Application Support/Claude")
    legacy_prefix = root + "/claude-code/"
    bundled_prefix = root + "/claude-code-fixed/"
    try:
        rows = subprocess.check_output(
            ["/bin/ps", "-axo", "pid=,ppid=,uid=,comm="], text=True,
            stderr=subprocess.DEVNULL, timeout=1,
        )
    except (OSError, subprocess.SubprocessError):
        return []
    processes = {}
    for row in rows.splitlines():
        fields = row.split(None, 3)
        if len(fields) == 4 and fields[0].isdigit() and fields[1].isdigit() and fields[2] == str(os.getuid()):
            processes[int(fields[0])] = (int(fields[1]), fields[3])

    pids = []
    desktop_hosts = {}
    for pid, (parent, executable) in processes.items():
        if executable.startswith(legacy_prefix):
            pids.append(pid)
            continue
        relative = executable.removeprefix(bundled_prefix)
        if relative == executable or not re.fullmatch(r"[A-Za-z0-9_-]+/claude\.app/Contents/MacOS/claude", relative):
            continue
        # Claude Desktop can put a same-user helper between itself and Code.
        # A folder name alone does not establish that Desktop launched it.
        while parent in processes and parent > 1 and parent != pid:
            next_parent, parent_executable = processes[parent]
            if parent_executable.endswith("/Claude.app/Contents/MacOS/Claude"):
                if parent not in desktop_hosts:
                    desktop_hosts[parent] = signed_claude_process(parent, "com.anthropic.claudefordesktop")
                if desktop_hosts[parent] and signed_claude_process(pid, "com.anthropic.claude-code"):
                    pids.append(pid)
                break
            parent = next_parent
    return pids


def claude_desktop_oauth() -> list[dict]:
    """The running desktop sessions' credentials, inspected at most once per run."""
    if "desktop_oauth" not in OS_MEMO:
        OS_MEMO["desktop_oauth"] = scan_desktop_oauth()
    return [dict(row) for row in OS_MEMO["desktop_oauth"]]


def scan_desktop_oauth() -> list[dict]:
    """Read the running desktop session's token in memory; never save or renew it.

    Desktop Claude supplies its children with host-managed OAuth credentials,
    independently of the terminal Keychain login. Only inspect this user's
    bundled Claude processes, and never expose environment text or tokens.
    """
    found = []
    try:
        for pid in sorted(desktop_code_pids(), reverse=True)[:4]:
            OS_READS["ps_env"] += 1
            try:
                env = subprocess.check_output(
                    ["/bin/ps", "eww", "-p", str(pid), "-o", "command="],
                    text=True, stderr=subprocess.DEVNULL, timeout=1,
                )
            except subprocess.SubprocessError:
                continue
            if not re.search(r"(?:^|\s)CLAUDE_CODE_ENTRYPOINT=claude-desktop(?:\s|$)", env):
                continue
            match = re.search(r"(?:^|\s)CLAUDE_CODE_OAUTH_TOKEN=([^\s]+)", env)
            if match:
                oauth = {"accessToken": match.group(1)}
                for field, name in (("accountUuid", "ACCOUNT"), ("organizationUuid", "ORGANIZATION")):
                    identifier = re.search(r"(?:^|\s)CLAUDE_CODE_" + name + r"_UUID=([^\s]+)", env)
                    if identifier:
                        oauth[field] = identifier.group(1)
                found.append(oauth)
    except (OSError, subprocess.SubprocessError, ValueError):
        pass
    return found


def bounded_json(path, maximum):
    try:
        with path.open("rb") as stream:
            raw = stream.read(maximum + 1)
        if len(raw) <= maximum:
            value = json.loads(raw)
            return value if isinstance(value, dict) else {}
    except (OSError, ValueError, RecursionError):
        pass
    return {}


def normalized_uuid(value):
    try:
        return str(uuid.UUID(value)) if isinstance(value, str) else None
    except ValueError:
        return None


def claude_identity(oauth):
    return (normalized_uuid(oauth.get("accountUuid")), normalized_uuid(oauth.get("organizationUuid"))) if oauth else (None, None)


def claude_desktop_context():
    if TEST_CONFIG is not None:
        history = TEST_CONFIG.get("claude_desktop_history")
        # Fixture identity evidence can change while the HTTP request is held.
        context = read_json(TEST_CONFIG_PATH) or {}
        account = normalized_uuid(context.get("claude_desktop_account"))
        credentials = context.get("claude_credentials", [])
        desktop_credentials = context.get("claude_desktop_credentials", [])
    else:
        desktop = Path.home() / "Library/Application Support/Claude"
        history = desktop / "plan-usage-history.json"
        if not history.is_file():
            history = None
        config = bounded_json(desktop / "config.json", 1024 * 1024) if history else {}
        account = normalized_uuid(config.get("lastKnownAccountUuid"))
        # Prefer the identity Claude Desktop passed to Code. When Code is
        # closed, corroborate Desktop's account with the existing OAuth store.
        desktop_credentials = claude_desktop_oauth() if account else []
        credentials = ([(claude_keychain_blob() or {}).get("claudeAiOauth"), claude_file_oauth()]
                       if not desktop_credentials else [])
    identities = {claude_identity(row) for row in (desktop_credentials or credentials) if isinstance(row, dict)}
    identities.discard((None, None))
    if len(identities) != 1:
        return None, None, None
    identity = next(iter(identities))
    binding = account_binding(*identity)
    if history and identity[0] == account and binding:
        return Path(history), identity[1], binding
    # A direct OAuth record can establish its own account even when Desktop
    # is signed into a different account or has no readable history.
    return None, None, binding if not desktop_credentials else None


def desktop_windows(path, org, now):
    history = bounded_json(path, 512 * 1024)
    if type(history.get("version")) is not int or history["version"] != 2 or not isinstance(history.get("samples"), list):
        return {}
    latest = {}
    for sample in history["samples"]:
        if not isinstance(sample, dict) or normalized_uuid(sample.get("org")) != org:
            continue
        stamp = sample.get("t")
        values = sample.get("u")
        if type(stamp) is not int or not (now - 30 * 86400) * 1000 <= stamp <= now * 1000 or not isinstance(values, dict):
            continue
        for window, key in (("five_hour", "fh"), ("seven_day", "sd")):
            raw = values.get(key)
            value = number(raw, None) if type(raw) in (int, float) else None
            if value is not None and 0 <= value <= 100 and stamp / 1000 > latest.get(window, (0, None))[0]:
                latest[window] = (stamp / 1000, value)
    return latest


def observe_claude_desktop(path, stamp=None):
    """Merge Desktop samples into the cache. With `stamp` (the Desktop and sign-in
    file stamp taken before observing), also record it with the account found,
    under the same lock, and only if those files did not change meanwhile."""
    global CLAUDE_ACTIVE_ACCOUNT
    cached = read_json(path) or {}
    history, org, binding = claude_desktop_context()
    CLAUDE_ACTIVE_ACCOUNT = binding
    # Cache observation must neither delay the reader behind another writer
    # nor acquire the provider fetch lock.
    samples = desktop_windows(history, org, time.time()) if history else {}
    desktop_present = any(cached.get(window + "_reading_source") == "claude_desktop" for window in WINDOW_DURATION)
    merges = bool(samples or desktop_present)
    if not merges and stamp is None:
        return True
    with cache_lock(path, blocking=False) as locked:
        if not locked:
            return False
        if stamp is not None and desktop_stamp() != stamp:
            # Desktop or the sign-in changed while observing; the next read observes again.
            return False
        if merges:
            merge_desktop_samples(path, history, binding, samples, desktop_present)
        if stamp is not None:
            record = {"stamp": stamp, "active_account": binding}
            if read_json(desktop_stamp_path()) != record:
                write_cache(desktop_stamp_path(), record)
    return True


def merge_desktop_samples(path, history, binding, samples, desktop_present):
    """Under the cache lock: Desktop samples replace older readings of the same account."""
    current = read_json(path) or {}
    before = current.copy()
    now = time.time()
    for window, pct_key, end_key in WINDOW_FIELDS:
        previous = current.get(window + "_account")
        keys = window_keys(window, pct_key, end_key)
        if current.get(window + "_reading_source") == "claude_desktop" and (history is None or previous != binding):
            for key in keys: current.pop(key, None)
        elif previous and binding and previous != binding:
            for key in keys: current.pop(key, None)
        if window not in samples:
            continue
        stamp, value = samples[window]
        if stamp <= number(current.get(window + "_fetched_at")) <= now:
            continue
        end = parse_expiry(current.get(end_key))
        reset_anchor = number(current.get(window + "_reset_acquired_at"))
        reset_proven = False
        if end and binding == previous:
            reset = end.timestamp()
            begin = reset - WINDOW_DURATION[window]
            reset_proven = now < reset and begin <= min(stamp, reset_anchor) <= max(stamp, reset_anchor) < reset
        current.update(dict(zip(keys, (
            value, end.isoformat() if reset_proven else None, stamp, stamp,
            "desktop_acquisition", "claude_desktop", binding, reset_anchor if reset_proven else None,
        ))))
    if binding:
        current["active_account"] = binding
    elif desktop_present:
        current.pop("active_account", None)
    if current != before:
        write_cache(path, current)


def desktop_files():
    if TEST_CONFIG is not None:
        history = TEST_CONFIG.get("claude_desktop_history")
        # The fixture's identity evidence lives in the test config file.
        return (Path(history) if history else None), TEST_CONFIG_PATH
    desktop = Path.home() / "Library/Application Support/Claude"
    return desktop / "plan-usage-history.json", desktop / "config.json"


def keychain_files():
    """Files whose change can mean a different terminal sign-in. The login
    keychain file changes whenever an item in it is written."""
    if TEST_CONFIG is not None:
        store = TEST_CONFIG.get("claude_store_file")
        return [Path(store)] if store else []
    return [Path.home() / "Library/Keychains/login.keychain-db"]


def keychain_stamp():
    return [file_stamp(path) for path in keychain_files()]


def file_stamp(path):
    try:
        st = os.stat(path) if path is not None else None
    except OSError:
        return None
    return [st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns] if st else None


def desktop_stamp() -> dict:
    """Which Desktop history and config files and which terminal sign-in an
    observation saw. A config change is how a Desktop account switch shows up;
    the sign-in files cover the account when Desktop Code is not running."""
    history, config = desktop_files()
    return {"history": file_stamp(history), "config": file_stamp(config),
            "sign_in": keychain_stamp() + ([] if TEST_CONFIG is not None else [file_stamp(claude_home() / ".credentials.json")])}


def identity_stamp() -> dict:
    """The part of the Desktop stamp that can mean another account: Desktop's
    config, the terminal sign-in, and whether Desktop's history exists (its
    presence decides which identity counts), not the samples appended to it."""
    stamp = desktop_stamp()
    history, _ = desktop_files()
    # The same regular-file test the identity resolver uses.
    stamp["history"] = history is not None and history.is_file()
    return stamp


def desktop_stamp_path() -> Path:
    return cache_file("statusline-claude-desktop-stamp.json")


def observe_desktop(path, stamp=None):
    """Observe Desktop and record the files and active account it saw. The stamp
    is taken first, so a change during observation is seen by the next read."""
    OS_READS["desktop_observe"] += 1
    return observe_claude_desktop(path, desktop_stamp() if stamp is None else stamp)


def observe_desktop_if_changed(path):
    """Cache-only reads observe Desktop only when its files changed since the
    last observation; otherwise they keep the account that observation found."""
    global CLAUDE_ACTIVE_ACCOUNT
    stamp = desktop_stamp()
    stored = read_json(desktop_stamp_path()) or {}
    account = stored.get("active_account")
    if stored.get("stamp") == stamp and "active_account" in stored and (account is None or isinstance(account, str)):
        CLAUDE_ACTIVE_ACCOUNT = account
        return
    if not observe_desktop(path, stamp):
        DESKTOP_PENDING[0] = True


def oauth_access(oauth: dict | None) -> str | None:
    if not isinstance(oauth, dict):
        return None
    token = oauth.get("accessToken")
    return token if isinstance(token, str) and token else None


def oauth_expired(oauth: dict | None) -> bool:
    if not isinstance(oauth, dict):
        return True
    try:
        exp = float(oauth.get("expiresAt") or 0)
    except (TypeError, ValueError):
        return False
    if exp <= 0:
        return False
    return exp <= (time.time() * 1000) + 60_000


def claude_candidates():
    if TEST_CONFIG is not None:
        rows = [("fixture", row) for row in TEST_CONFIG.get("claude_credentials", [])]
        if TEST_CONFIG.get("claude_store_file"):
            rows.insert(0, ("keychain", (claude_keychain_blob() or {}).get("claudeAiOauth")))
    else:
        keychain = claude_keychain_blob() or {}
        rows = [("keychain", keychain.get("claudeAiOauth")), ("file", claude_file_oauth())]
    seen = set()
    for source, oauth in rows:
        token = oauth_access(oauth)
        if token and token not in seen and not oauth_expired(oauth):
            seen.add(token)
            yield oauth, source
    if TEST_CONFIG is None:
        for desktop in claude_desktop_oauth():
            token = oauth_access(desktop)
            if token and token not in seen:
                seen.add(token)
                yield desktop, "desktop_session"
    if not seen:
        for source, oauth in rows:
            if oauth_access(oauth):
                yield oauth, source
                break


def claude_store_command(blob: dict) -> str:
    """The `security -i` command that replaces the terminal sign-in, as Claude Code does."""
    hexed = json.dumps(blob, separators=(",", ":")).encode("utf-8").hex()
    user = os.environ.get("USER") or ""
    account = user if re.fullmatch(r"[A-Za-z0-9._-]+", user) else "claude-code-user"
    return f'add-generic-password -U -a "{account}" -s "{CLAUDE_KEYCHAIN_SERVICE}" -X "{hexed}"\n'


def claude_store_fits(blob: dict) -> bool:
    """Whether a renewed sign-in could still be written. Renewal rotates the refresh
    token, so it must not start when the replacement cannot be saved."""
    if TEST_CONFIG is not None:
        return True
    oauth = blob.get("claudeAiOauth") if isinstance(blob.get("claudeAiOauth"), dict) else {}
    tokens = sum(len(str(oauth.get(k) or "")) for k in ("accessToken", "refreshToken"))
    growth = (RENEWAL_TOKEN_FACTOR - 1) * tokens + RENEWAL_METADATA_BYTES  # the current tokens are already counted
    return len(claude_store_command(blob)) + 2 * growth <= SECURITY_STDIN_LIMIT  # hex doubles each byte


def claude_store_write(blob: dict) -> bool:
    """Replace the terminal sign-in exactly as Claude Code does (`security -i` on stdin).
    Credentials never go in process arguments, so an oversized item is refused."""
    if TEST_CONFIG is not None:
        write_cache(Path(TEST_CONFIG["claude_store_file"]), blob)
        OS_MEMO.pop("keychain", None)
        return True
    command = claude_store_command(blob)
    if len(command) > SECURITY_STDIN_LIMIT:
        return False
    try:
        done = subprocess.run(["security", "-i"], input=command, text=True,
                              capture_output=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return False
    if done.returncode == 0:
        # Later readers this run must see the renewed sign-in.
        OS_MEMO.pop("keychain", None)
    return done.returncode == 0


@contextmanager
def claude_refresh_lock():
    """Hold Claude Code's own refresh locks (proper-lockfile directories).

    Claude Code re-reads the sign-in inside these locks and adopts a token
    renewed by another process, so renewing here cannot race its rotation.
    """
    home = Path(TEST_CONFIG["claude_home"]) if TEST_CONFIG is not None else claude_home()
    paths = [home / ".oauth_refresh.lock", Path(str(home.resolve()) + ".lock")]
    held = []
    try:
        for path in paths:
            try:
                path.mkdir()
            except FileExistsError:
                try:
                    # Holders touch the lock every 5 s; Claude treats 60 s as stale.
                    stale = time.time() - path.stat().st_mtime > 120
                    if stale:
                        path.rmdir()
                        path.mkdir()
                    else:
                        yield False
                        return
                except OSError:
                    yield False
                    return
            except OSError:
                yield False
                return
            held.append(path)
        yield True
    finally:
        for path in reversed(held):
            try:
                path.rmdir()
            except OSError:
                pass


def renew_claude_terminal(active_account=None) -> str:
    """Renew an expired terminal sign-in so the reader never depends on an
    open Claude Code session. Returns a non-secret outcome for diagnostics."""
    if TEST_CONFIG is not None and not TEST_CONFIG.get("claude_store_file"):
        return "skipped"
    # Renewal rewrites Claude Code's Keychain item, so outside test mode it is opt-in.
    if TEST_CONFIG is None and not (Path.home() / "Library/Application Support/UsageTouchBar/renew-claude-signin").exists():
        return "disabled"
    oauth = (claude_keychain_blob() or {}).get("claudeAiOauth")
    if not isinstance(oauth, dict) or not oauth.get("refreshToken") or not oauth_expired(oauth):
        return "not_needed"
    if active_account and account_binding(*claude_identity(oauth)) != active_account:
        return "inactive_account"
    meta_path = cache_file("statusline-claude-renewal.json")
    meta = read_json(meta_path) or {}
    now = time.time()
    if now < float(meta.get("next_attempt_at") or 0):
        return "cooldown"
    # A rejected refresh token stays rejected until Claude signs in again.
    if meta.get("rejected_expires_at") is not None and meta.get("rejected_expires_at") == oauth.get("expiresAt"):
        return "rejected"
    result, wait, rejected = "failed", 300, None
    with claude_refresh_lock() as held:
        if not held:
            return "lock_busy"
        blob = claude_keychain_blob(fresh=True) or {}
        oauth = blob.get("claudeAiOauth")
        if not isinstance(oauth, dict) or not oauth.get("refreshToken"):
            return "not_needed"
        if active_account and account_binding(*claude_identity(oauth)) != active_account:
            return "inactive_account"
        if not oauth_expired(oauth):
            result, wait = "adopted", 0
        elif not claude_store_fits(blob):
            # The rotated tokens could not be saved; leave the sign-in as it is.
            result, wait = "store_too_large", 3600
        elif not claude_store_write(blob):
            # Prove the item is writable before the server rotates the token;
            # a refused write afterwards would sign terminal Claude Code out.
            result, wait = "store_unwritable", 3600
        else:
            scopes = oauth.get("scopes") if isinstance(oauth.get("scopes"), list) else []
            body = {"grant_type": "refresh_token", "refresh_token": oauth["refreshToken"],
                    "client_id": oauth.get("clientId") or CLAUDE_CLIENT_ID, "scope": " ".join(scopes)}
            req = urllib.request.Request(TEST_CONFIG["claude_token_url"] if TEST_CONFIG is not None else CLAUDE_TOKEN_URL,
                                         data=json.dumps(body).encode(), method="POST",
                                         headers={"Content-Type": "application/json", "User-Agent": "claude-cli"})
            try:
                if remaining_budget() < 30: raise OperationBudget("renewal reserve")
                reply = request_json(req, timeout=15)
                access, expires_in = reply.get("access_token"), float(reply.get("expires_in"))
                if not isinstance(access, str) or not access or not math.isfinite(expires_in) or expires_in <= 0:
                    raise ValueError("malformed token response")
                renewed = dict(oauth)
                renewed["accessToken"] = access
                renewed["refreshToken"] = reply.get("refresh_token") or oauth["refreshToken"]
                renewed["expiresAt"] = int(time.time() * 1000 + expires_in * 1000)
                if isinstance(reply.get("refresh_token_expires_in"), (int, float)):
                    renewed["refreshTokenExpiresAt"] = int(time.time() * 1000 + reply["refresh_token_expires_in"] * 1000)
                if isinstance(reply.get("scope"), str) and reply["scope"].split():
                    renewed["scopes"] = reply["scope"].split()
                updated = dict(blob)
                updated["claudeAiOauth"] = renewed
                # One retry: the server already rotated the refresh token.
                if (claude_store_write(updated) or claude_store_write(updated)) and \
                        oauth_access((claude_keychain_blob() or {}).get("claudeAiOauth")) == access:
                    result, wait = "renewed", 0
                else:
                    result = "store_failed"
            except urllib.error.HTTPError as exc:
                note_http(exc)
                if exc.code == 429:
                    result, wait = "rate_limited", max(300, retry_seconds(exc.headers.get("Retry-After") if exc.headers else None))
                elif exc.code in (400, 401, 403):
                    result, wait, rejected = "rejected", 0, oauth.get("expiresAt")
                exc.close()
            except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, ValueError, TypeError, OSError) as exc:
                result = transport_outcome(exc)
                ATTEMPT["outcome"] = "renewal_" + result
    write_cache(meta_path, {"last_result": result, "last_at": time.time(),
                            "next_attempt_at": time.time() + wait, "rejected_expires_at": rejected})
    return result


def choose_claude_oauth() -> tuple[dict | None, str]:
    return next(claude_candidates(), (None, ""))


def claude_api_get(token: str) -> tuple[dict | None, int | None, int]:
    req = urllib.request.Request(
        CLAUDE_USAGE_URL,
        headers={
            "Authorization": "Bearer " + token,
            "Accept": "application/json",
            "anthropic-beta": CLAUDE_BETA,
            "User-Agent": "claude-cli",
        },
    )
    try:
        payload = request_json(req)
    except urllib.error.HTTPError as exc:
        note_http(exc)
        server = retry_seconds(exc.headers.get("Retry-After") if exc.headers else None) if exc.code == 429 else 0
        exc.close()
        return None, exc.code, server
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, ValueError, OSError) as exc:
        ATTEMPT["outcome"] = transport_outcome(exc)
        return None, None, 0
    return (payload if isinstance(payload, dict) else None), 200, 0


def reset_date(raw) -> datetime | None:
    try:
        if isinstance(raw, bool): return None
        if isinstance(raw, (int, float)) and math.isfinite(raw):
            val = float(raw)
            if val > 1e12: val /= 1000.0
            end = datetime.fromtimestamp(val, tz=timezone.utc)
        else:
            end = parse_expiry(raw)
        return end
    except (ValueError, OverflowError, OSError):
        return None


def period_end_iso(raw, duration=None) -> str | None:
    end = reset_date(raw)
    if end is None:
        return None
    left = end.timestamp() - time.time()
    return end.isoformat() if left > 0 and (duration is None or left <= duration + 1) else None


def usage_window_percent(window) -> float | None:
    if not isinstance(window, dict):
        return None
    raw = window.get("used_percentage")
    if raw is None:
        raw = window.get("utilization")
    if raw is None:
        return None
    try:
        pct = float(raw)
        return pct if not isinstance(raw, bool) and math.isfinite(pct) and 0 <= pct <= 100 else None
    except (TypeError, ValueError, OverflowError):
        return None


def claude_windows_snapshot(limits: dict, *, trusted: bool = False, binding=None) -> dict | None:
    if not isinstance(limits, dict): return None
    now = time.time()
    snap = {}
    for src, pct_key, end_key in WINDOW_FIELDS:
        window = limits.get(src)
        pct = usage_window_percent(window)
        if not isinstance(window, dict) or pct is None:
            if trusted:
                ATTEMPT.setdefault("window_reasons", {})[src] = "missing_window" if window is None else "invalid_percent"
            continue
        end = period_end_iso(window.get("resets_at") or window.get("resetsAt"), WINDOW_DURATION[src])
        if end is None:
            if trusted:
                ATTEMPT.setdefault("window_reasons", {})[src] = "invalid_or_ended_reset"
            continue
        snap[pct_key] = pct
        snap[end_key] = end
        snap[src + "_fetched_at"] = now if trusted else None
        snap[src + "_observed_at"] = now
        snap[src + "_freshness_basis"] = "api_acquisition" if trusted else "unverified_native_receipt"
        snap[src + "_reading_source"] = "usage_api" if trusted else "claude_native"
        snap[src + "_account"] = binding
        snap[src + "_reset_acquired_at"] = now if binding else None
    if not snap: return None
    if trusted:
        snap.update(fetched_at=now, active_account=binding)
    return snap

def remember_claude_limits(limits: dict, payload: dict | None = None) -> None:
    # No native measurement timestamp has been validated. Replayed receipts
    # may supply values, but never renew acquisition age or the API budget.
    snap = claude_windows_snapshot(limits)
    if not snap: return
    path = cache_file("statusline-claude-weekly.json")
    with cache_lock(path):
        current = read_json(path) or {}
        changed = False
        for src, pct_key, end_key in WINDOW_FIELDS:
            if pct_key not in snap or current.get(src + "_reading_source") == "claude_desktop": continue
            # Unchanged native replay must not erase a trusted API acquisition,
            # and rewriting it only to move observed_at would wake every reader.
            if current.get(pct_key) == snap[pct_key] and current.get(end_key) == snap[end_key]:
                continue
            for key in window_keys(src, pct_key, end_key):
                current[key] = snap[key]
            changed = True
        if changed:
            current.setdefault("source", "claude_code")
            write_cache(path, current)

def fetch_claude_weekly() -> dict | None:
    started_at = time.time()
    path = cache_file("statusline-claude-weekly.json")
    # Renew an expired terminal sign-in under Claude Code's own refresh lock
    # (owner-authorized 2026-10-15); desktop session tokens are never written.
    active_account = CLAUDE_ACTIVE_ACCOUNT
    ATTEMPT["renewal"] = renew_claude_terminal(active_account)
    candidates = ((row, source) for row, source in claude_candidates()
                  if not active_account or account_binding(*claude_identity(row)) == active_account)
    oauth, source = next(candidates, (None, ""))
    ATTEMPT["credential_source"] = source or "unavailable"
    token = oauth_access(oauth)
    if not token:
        error = "account_mismatch" if active_account else "sign_in_required"
        record_fetch_error(path, error, 120, started_at)
        return None
    if oauth_expired(oauth):
        record_fetch_error(path, "sign_in_expired", 120, started_at)
        return None
    payload, code, server = claude_api_get(token)
    if code == 401:
        for alternate, alternate_source in candidates:
            if oauth_expired(alternate):
                continue
            source = alternate_source
            oauth = alternate
            ATTEMPT["credential_source"] = source
            payload, code, server = claude_api_get(oauth_access(alternate))
            if code != 401:
                break
    if code in (401, 403, 429):
        error = "rate_limited" if code == 429 else ("sign_in_expired" if code == 401 else "access_denied")
        record_fetch_error(path, error, server if code == 429 else 120, started_at, server)
        return None
    binding = account_binding(*claude_identity(oauth))
    snap = claude_windows_snapshot(payload or {}, trusted=True, binding=active_account)
    if not snap:
        record_fetch_error(path, "network_error" if code is None else "usage_unavailable", 60, started_at)
        return None
    identity = identity_stamp()
    observe_desktop(path)
    current_account = CLAUDE_ACTIVE_ACCOUNT
    if ((active_account and current_account != active_account)
            or (current_account and current_account != binding)):
        record_fetch_error(path, "account_mismatch", 120, started_at)
        return None
    snap["active_account"] = current_account
    ATTEMPT["complete_acquisition"] = all(window_fresh(snap, w, 65) for w, _, _ in WINDOW_FIELDS)
    snap["source"] = "usage_api"
    snap["credential_source"] = source
    # A sign-in or Desktop account change after the check above must not merge
    # this response for the account that left. Identity is re-read outside the
    # cache lock; under it only the file stamp is compared.
    for _ in range(3):
        latest = identity_stamp()
        if latest != identity:
            if claude_desktop_context()[2] != current_account:
                break
            identity = latest
        merged = merge_acquisition(path, snap, started_at, lambda seen=identity: identity_stamp() == seen)
        if merged is not None:
            return merged
    record_fetch_error(path, "account_mismatch", 120, started_at)
    return None


def claude_weekly_snapshot(trigger: str) -> dict | None:
    # A status-line clock tick must obey the same usage polling budget as the
    # Touch Bar. Explicit manual refresh already has its own bounded path.
    snap = provider_snapshot("claude", fetch_claude_weekly)
    return account_view(snap, CLAUDE_ACTIVE_ACCOUNT) if snap else None


PARTIAL = " ▏▎▍▌▋▊▉█"


def bar(pct: float, width: int = BAR_WIDTH) -> str:
    eighths = max(0.0, min(100.0, pct)) * width * 8.0 / 100.0
    full = int(eighths) // 8
    rem = int(eighths) % 8
    full = min(width, full)
    cells = ["█"] * full
    if rem and full < width:
        cells.append(PARTIAL[rem])
    cells.extend(["░"] * (width - len(cells)))
    return "".join(cells)


def bar_color(pct: float, *, weekly: bool = False) -> str:
    """Usage remaining-to-limit: high used is bad (red), low is good (green)."""
    if pct >= 80:
        return "31"
    if pct >= (70 if weekly else 50):
        return "33"
    return "32"


def remaining_bar_color(pct: float) -> str:
    """Time remaining: full is good (green), empty is bad (red)."""
    if pct >= 80:
        return "32"
    if pct >= 50:
        return "33"
    return "31"


def fmt_reset_seconds(remaining: int) -> str:
    if remaining <= 0:
        return "now"
    days, rem = divmod(remaining, 86400)
    hours, rem = divmod(rem, 3600)
    minutes = rem // 60
    if days:
        return f"{days}d{hours}h"
    if hours:
        return f"{hours}h{minutes}m"
    return f"{minutes}m"


# Reset clocks are shown in the Mac's own time zone.
def fmt_local_clock(end: datetime) -> str:
    local = end.astimezone()
    return local.strftime("%-d %b %-I:%M%p").replace("AM", "am").replace("PM", "pm")


DAYS = ("Mon", "Tue", "Wed", "Thur", "Fri", "Sat", "Sun")


def fmt_local_hm(end: datetime) -> str:
    local = end.astimezone()
    hour = int(local.strftime("%I"))
    minute = local.strftime("%M")
    suffix = "am" if local.hour < 12 else "pm"
    return f"{hour}:{minute}{suffix}"


def fmt_local_day_hm(end: datetime) -> str:
    local = end.astimezone()
    return f"{DAYS[local.weekday()]} {fmt_local_hm(end)}"


def fmt_reset(end_raw) -> str | None:
    end = reset_date(end_raw)
    if end is None:
        return None
    remaining = int(end.timestamp() - time.time())
    clock = fmt_local_clock(end)
    left = fmt_reset_seconds(remaining)
    if clock:
        return f"{left} · {clock}"
    return left


def whole_percent(pct: float, *, weekly: bool) -> str:
    return str(math.floor(pct)) if weekly else f"{pct:.0f}"


def usage_bar_text(
    label: str,
    pct: float | None,
    reset: str | None,
    remaining: bool = False,
    *, weekly: bool = False,
) -> str:
    if pct is None:
        return f"{label} —"
    color = remaining_bar_color(pct) if remaining else bar_color(pct, weekly=weekly)
    shown = whole_percent(pct, weekly=weekly) if pct >= 10 else f"{pct:.1f}"
    parts = [
        f"\033[{color}m{bar(pct)}\033[0m",
        f"\033[{color}m{shown}%\033[0m",
    ]
    if reset:
        parts.append(reset)
    return f"{label} " + " ".join(parts)


def weekly_segment(snap: dict | None) -> str:
    if not snap:
        return usage_bar_text("week", None, None)
    try:
        pct = float(snap["percent"])
    except (KeyError, TypeError, ValueError):
        return usage_bar_text("week", None, None)
    return usage_bar_text("week", pct, fmt_reset(snap.get("period_end")), weekly=bool(snap.get("terminal_weekly")))


def fmt_local_date(end: datetime) -> str:
    return end.astimezone().strftime("%-d %b")


def trial_remaining_pct(snap: dict, end: datetime) -> float | None:
    start = parse_expiry(snap.get("trial_start"))
    if start is None:
        return None
    total = (end - start).total_seconds()
    if total <= 0:
        return 0.0
    left = (end - datetime.now(timezone.utc)).total_seconds()
    return max(0.0, min(100.0, left * 100.0 / total))


def account_segment(snap: dict | None) -> str | None:
    if not snap:
        return None
    if snap.get("is_trial"):
        end = parse_expiry(snap.get("trial_end"))
        if end is None:
            return None
        remaining = int((end - datetime.now(timezone.utc)).total_seconds())
        left = fmt_reset_seconds(remaining)
        clock = fmt_local_clock(end)
        pct = trial_remaining_pct(snap, end)
        if remaining <= 0:
            color = "31"
            body = "ended"
        elif pct is not None:
            color = remaining_bar_color(pct)
            body = f"{left} · {clock}"
        elif remaining <= 12 * 3600:
            color = "31"
            body = f"{left} · {clock}"
        elif remaining <= 36 * 3600:
            color = "33"
            body = f"{left} · {clock}"
        else:
            color = "32"
            body = f"{left} · {clock}"
        if pct is None:
            return f"\033[{color}mtrial\033[0m {body}"
        return f"\033[{color}mtrial\033[0m {usage_bar_text('', pct, None, remaining=True).strip()} {body}"
    end = parse_expiry(snap.get("renew_at"))
    if end is None:
        return None
    return f"renew {fmt_local_date(end)}"


def claude_bar(label: str, pct, end_raw) -> str:
    try:
        shown = float(pct) if pct is not None else None
    except (TypeError, ValueError):
        shown = None
    return usage_bar_text(label, shown, fmt_reset(end_raw), weekly=label == "7d")


def claude_usage_segments(payload: dict) -> list[str]:
    limits = payload.get("rate_limits") if isinstance(payload.get("rate_limits"), dict) else {}
    remember_claude_limits(limits, payload)
    bits = []
    for key, label in (("five_hour", "5h"), ("seven_day", "7d")):
        window = limits.get(key)
        if not isinstance(window, dict):
            continue
        pct = usage_window_percent(window)
        reset = fmt_reset(window.get("resets_at") or window.get("resetsAt"))
        bits.append(usage_bar_text(label, pct, reset, weekly=key == "seven_day"))
    return bits


def claude_snapshot_segments(trigger: str) -> list[str]:
    snap = claude_weekly_snapshot(trigger) or {}
    return [
        claude_bar("5h", snap.get("five_hour_percent"), snap.get("five_hour_end")),
        claude_bar("7d", snap.get("percent"), snap.get("period_end")),
    ]


def looks_like_claude(payload: dict) -> bool:
    if isinstance(payload.get("rate_limits"), dict):
        return True
    model = payload.get("model") if isinstance(payload.get("model"), dict) else {}
    mid = str(model.get("id") or model.get("display_name") or "")
    return "claude" in mid.lower() or "opus" in mid.lower() or "sonnet" in mid.lower() or "haiku" in mid.lower()


def looks_like_grok(payload: dict) -> bool:
    if payload.get("trigger") in ("state", "refresh_interval"):
        return True
    ctx = payload.get("context_window") if isinstance(payload.get("context_window"), dict) else {}
    if "context_tokens" in ctx or "session_input_tokens" in ctx:
        return True
    model = payload.get("model") if isinstance(payload.get("model"), dict) else {}
    mid = str(model.get("id") or model.get("display_name") or "")
    return "grok" in mid.lower()


def usage_segments(payload: dict, home: Path, trigger: str) -> list[str]:
    claude_bits = claude_usage_segments(payload)
    if claude_bits:
        return claude_bits
    if looks_like_claude(payload):
        return claude_snapshot_segments(trigger)
    if looks_like_grok(payload):
        snap = grok_weekly_snapshot(home, terminal=True, trigger=trigger)
        bits = [weekly_segment(snap)]
        account = account_segment(snap)
        if account:
            bits.append(account)
        return bits
    return []


def session_segments(payload: dict) -> list[str]:
    workspace = payload.get("workspace") if isinstance(payload.get("workspace"), dict) else {}
    ctx = payload.get("context_window") if isinstance(payload.get("context_window"), dict) else {}
    cost = payload.get("cost") if isinstance(payload.get("cost"), dict) else {}
    turn = payload.get("turn") if isinstance(payload.get("turn"), dict) else {}

    cwd = workspace.get("current_dir") or payload.get("cwd") or ""
    parts = [basename(str(cwd)) if cwd else "?"]

    pct = ctx.get("used_percentage")
    if pct is not None:
        try:
            parts.append(f"{int(float(pct))}% ctx")
        except (TypeError, ValueError):
            pass

    cost_s = fmt_cost(cost.get("total_cost_usd"))
    if cost_s:
        parts.append(cost_s)

    timer = fmt_timer(turn.get("started_at_ms"))
    if timer:
        parts.append(timer)

    session = payload.get("session_name")
    if isinstance(session, str) and session.strip():
        parts.append(session.strip()[:40])

    return parts


def parse_cli(argv: list[str]) -> tuple[str, str]:
    fmt = "tui"
    slot = "all"
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("--format", "-f") and i + 1 < len(argv):
            fmt = argv[i + 1].strip().lower()
            i += 2
            continue
        if arg.startswith("--format="):
            fmt = arg.split("=", 1)[1].strip().lower()
            i += 1
            continue
        if arg in ("--slot", "-s") and i + 1 < len(argv):
            slot = argv[i + 1].strip().lower()
            i += 2
            continue
        if arg.startswith("--slot="):
            slot = arg.split("=", 1)[1].strip().lower()
            i += 1
            continue
        if arg == "--btt":
            fmt = "btt"
            i += 1
            continue
        if arg in ("--touchbar", "--mtmr"):
            fmt = "touchbar"
            i += 1
            continue
        if arg == "--plain":
            fmt = "plain"
            i += 1
            continue
        i += 1
    fmt = {"tb": "touchbar", "mtmr": "touchbar", "json": "btt", "text": "plain"}.get(fmt, fmt)
    if fmt not in ("tui", "plain", "touchbar", "btt", "slots"):
        fmt = "tui"
    if slot in ("account", "renew"):
        slot = "trial"
    if slot == "trial":
        slot = "codex"
    if slot == "claude":
        slot = "week"
    if slot not in ("all", "week", "codex", "session"):
        slot = "all"
    return fmt, slot


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False
    return True


def live_session_cwd(home: Path) -> str | None:
    path = home / "active_sessions.json"
    try:
        rows = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError):
        return None
    if not isinstance(rows, list):
        return None
    best = None
    best_at = ""
    for row in rows:
        if not isinstance(row, dict):
            continue
        try:
            pid_n = int(row.get("pid"))
        except (TypeError, ValueError):
            continue
        if not pid_alive(pid_n):
            continue
        opened = str(row.get("opened_at") or "")
        if best is None or opened >= best_at:
            best = row
            best_at = opened
    if not best:
        return None
    cwd = best.get("cwd")
    return basename(str(cwd)) if cwd else None


def reset_remaining(end_raw) -> int | None:
    if isinstance(end_raw, (int, float)):
        return int(end_raw - time.time())
    if isinstance(end_raw, str) and end_raw:
        end = parse_expiry(end_raw)
        if end is not None:
            return int((end - datetime.now(timezone.utc)).total_seconds())
    return None


def compact_reset(end_raw) -> str | None:
    remaining = reset_remaining(end_raw)
    if remaining is None:
        return None
    return fmt_reset_seconds(remaining)


def compact_reset_short(end_raw) -> str | None:
    """One unit so two provider buttons still fit on the Touch Bar."""
    remaining = reset_remaining(end_raw)
    if remaining is None:
        return None
    if remaining <= 0:
        return "0m"
    days, rem = divmod(remaining, 86400)
    hours, rem = divmod(rem, 3600)
    if days:
        return f"{days}d"
    if hours:
        return f"{hours}h"
    return f"{rem // 60}m"


def compact_bar(pct: float, width: int = COMPACT_BAR_WIDTH) -> str:
    """Full/empty blocks only. Partial shades do not render on the Touch Bar."""
    clamped = max(0.0, min(100.0, pct))
    filled = int(round(clamped * width / 100.0))
    if clamped > 0 and filled == 0:
        filled = 1
    filled = min(width, max(0, filled))
    return "█" * filled + "·" * (width - filled)


def snapshot_has_usage(snap: dict | None) -> bool:
    if not isinstance(snap, dict):
        return False
    for key in ("percent", "five_hour_percent"):
        if snap.get(key) is not None:
            return True
    return False


# Worst case is "Claude 5h ████ 100% 23h 7d ████ 100% 23h" (43).
# The Touch Bar strip refuses anything longer by dropping the reset times.
TOUCH_PAIR_MAX = 44


def compact_window(
    label: str,
    pct,
    end_raw,
    width: int = DUAL_BAR_WIDTH,
    *,
    reset: bool = True,
) -> tuple[str, str]:
    try:
        value = float(pct)
    except (TypeError, ValueError):
        return f"{label} —", "90"
    shown = whole_percent(value, weekly=label == "7d") + "%"
    parts = [label, compact_bar(value, width), shown]
    if reset:
        short = compact_reset_short(end_raw)
        if short:
            parts.append(short)
    return " ".join(parts), bar_color(value, weekly=label == "7d")


def compact_pair(name: str, snap: dict | None) -> tuple[str, str]:
    five_pct = None if not snap else snap.get("five_hour_percent")
    five_end = None if not snap else snap.get("five_hour_end")
    week_pct = None if not snap else snap.get("percent")
    week_end = None if not snap else snap.get("period_end")
    five_text, five_color = compact_window("5h", five_pct, five_end)
    week_text, week_color = compact_window("7d", week_pct, week_end)
    text = f"{name} {five_text} {week_text}"
    if len(text) > TOUCH_PAIR_MAX:
        five_text, five_color = compact_window("5h", five_pct, five_end, reset=False)
        week_text, week_color = compact_window("7d", week_pct, week_end, reset=False)
        text = f"{name} {five_text} {week_text}"
    return text, worse_color([five_color, week_color])


def compact_usage(label: str, snap: dict | None) -> tuple[str, str] | None:
    if not snap:
        return f"{label} —", "90"
    try:
        pct = float(snap["percent"])
    except (KeyError, TypeError, ValueError):
        return f"{label} —", "90"
    shown = f"{pct:.0f}" if pct >= 10 else f"{pct:.1f}"
    parts = [label, compact_bar(pct), f"{shown}%"]
    reset = compact_reset(snap.get("period_end"))
    if reset:
        parts.append(reset)
    return " ".join(parts), bar_color(pct)


def compact_account(snap: dict | None) -> tuple[str, str] | None:
    if not snap:
        return None
    if snap.get("is_trial"):
        end = parse_expiry(snap.get("trial_end"))
        if end is None:
            return None
        remaining = int((end - datetime.now(timezone.utc)).total_seconds())
        left = fmt_reset_seconds(remaining)
        pct = trial_remaining_pct(snap, end)
        if remaining <= 0:
            return "trial ended", "31"
        if pct is not None:
            shown = f"{pct:.0f}" if pct >= 10 else f"{pct:.1f}"
            return (
                f"trial {compact_bar(pct)} {shown}% {left}",
                remaining_bar_color(pct),
            )
        if remaining <= 12 * 3600:
            color = "31"
        elif remaining <= 36 * 3600:
            color = "33"
        else:
            color = "32"
        return f"trial {left}", color
    end = parse_expiry(snap.get("renew_at"))
    if end is None:
        return None
    return f"renew {fmt_local_date(end)}", "90"


def touch_basename(path: str) -> str:
    name = basename(path)
    if len(name) <= 18:
        return name
    return name[:17] + "…"


def compact_session(payload: dict, home: Path) -> tuple[str, str] | None:
    workspace = payload.get("workspace") if isinstance(payload.get("workspace"), dict) else {}
    cwd = workspace.get("current_dir") or payload.get("cwd") or ""
    ctx = payload.get("context_window") if isinstance(payload.get("context_window"), dict) else {}
    parts: list[str] = []
    if cwd:
        parts.append(touch_basename(str(cwd)))
    else:
        live = live_session_cwd(home)
        if live:
            parts.append(touch_basename(live))
    pct = ctx.get("used_percentage")
    if pct is not None:
        try:
            parts.append(f"{int(float(pct))}%")
        except (TypeError, ValueError):
            pass
    if not parts:
        return None
    return " ".join(parts), "90"


def collect_compact(payload: dict, home: Path, trigger: str) -> list[tuple[str, str, str]]:
    remember_claude_limits(payload.get("rate_limits"), payload)
    claude_snap = claude_weekly_snapshot(trigger)
    codex_snap = account_view(codex_weekly_snapshot(home, trigger) or {}, None)
    items: list[tuple[str, str, str]] = []
    week = compact_pair("Claude", claude_snap)
    if week:
        items.append(("week",) + week)
    codex = compact_pair("Codex", codex_snap)
    if codex:
        items.append(("codex",) + codex)
    session = compact_session(payload, home)
    if session:
        items.append(("session",) + session)
    return items


def worse_color(colors: list[str]) -> str:
    rank = {"31": 3, "33": 2, "32": 1, "90": 0, "0": 0}
    best = "90"
    best_n = -1
    for color in colors:
        n = rank.get(color, 0)
        if n > best_n:
            best, best_n = color, n
    return best


def ansi_wrap(text: str, color: str) -> str:
    return f"\033[{color}m{text}\033[0m"


def btt_rgba(color: str, *, background: bool = False) -> str:
    r, g, b = ANSI_RGB.get(color, ANSI_RGB["0"])
    if background:
        return f"{max(0, r // 6)},{max(0, g // 6)},{max(0, b // 6)},255"
    return f"{r},{g},{b},255"


def touch_meter(pct_raw, end_raw, *, when: str, weekly: bool = False, grok_weekly: bool = False) -> dict:
    """Keep the last peer reading while a reset awaits a new window."""
    end = parse_expiry(end_raw) if isinstance(end_raw, str) else None
    try:
        pct = number(pct_raw, None)
    except (TypeError, ValueError):
        pct = None
    now = datetime.now(timezone.utc)
    expired = end is not None and end <= now
    if expired:
        end = None
        if grok_weekly:
            pct = None
    label = ""
    resets_at = None
    if end is not None:
        resets_at = end.timestamp() if grok_weekly else int(end.timestamp())
        if when == "clock":
            label = fmt_local_hm(end)
        elif when == "day":
            label = fmt_local_day_hm(end)
    if pct is None:
        color = "90"
    else:
        pct = max(0.0, min(100.0, pct))
        color = bar_color(pct, weekly=weekly)
    return {"pct": pct, "end": label, "resets_at": resets_at, "color": btt_rgba(color), "expired": expired}


def account_view(snapshot, binding):
    snap = snapshot.copy()
    snap["active_account"] = binding
    for window, pct_key, end_key in WINDOW_FIELDS:
        previous = snap.get(window + "_account")
        invalid = (isinstance(snap.get(pct_key), bool) or
                   (snap.get(pct_key) is not None and number(snap[pct_key], None) is None) or
                   not within_horizon(snap, window, parse_expiry(snap.get(end_key)), time.time()))
        if invalid or (previous and binding and previous != binding):
            for key in window_keys(window, pct_key, end_key):
                snap.pop(key, None)
    return snap


def grok_display(snap, meta):
    if snap.get("sign_in_unavailable"):
        meta = grok_server_backoff(meta)
    else:
        cached = {} if snap.get("sign_in_changed") else snap
        meta = grok_refresh_state(meta, cached, snap.get("credential_binding"))
        # A reader can see a new snapshot just before its refresh metadata
        # is updated. The snapshot owns partial state and its measurement.
        last_failure = meta.get("last_failure")
        failed_at = number(last_failure.get("at")) if isinstance(last_failure, dict) else 0
        if number(snap.get("reading_at")) > max(failed_at, number(meta.get("error_at"))):
            meta = {k: v for k, v in meta.items() if k not in ("error", "retry_at", "current_failure")}
        if snap.get("partial") and not meta.get("current_failure"):
            meta = {**meta, "current_failure": "partial_response"}
        error = meta.get("error") or snap.get("error")
        if error in ("sign_in_expired", "access_denied"):
            snap = {k: snap[k] for k in ("sign_in_changed",) if k in snap}
        if error:
            snap = {**snap, "error": error, "retry_at": meta.get("retry_at", snap.get("retry_at"))}
    return snap, meta


def grok_footer_snapshot(home, trigger):
    snap = grok_weekly_snapshot(home, trigger=trigger)
    if snap.get("sign_in_unavailable") or snap.get("sign_in_changed"):
        return {}
    path = grok_cache_path()
    meta = trusted_server_retry(read_json(path.with_name(path.name + ".refresh.json")) or {})
    return grok_display(account_view(snap, None), meta)[0]


def touch_card(name: str, *, weekly_when: str, grok_snapshot: dict | None = None) -> dict:
    provider = name.lower()
    path = grok_cache_path() if provider == "grok" else cache_file("statusline-" + provider + "-weekly.json")
    # Separate reader subprocesses share this clock, including CLT Python 3.9.
    if provider == "grok":
        snap = grok_snapshot or {}
        read_at = snap.get("read_at")
    else:
        read_at = time.clock_gettime(time.CLOCK_MONOTONIC)
        snap = read_json(path) or {}
    if name == "Codex":
        active = load_codex_auth()
        binding = account_binding(active[1]) if active else None
    else:
        binding = CLAUDE_ACTIVE_ACCOUNT if provider == "claude" else None
    snap = account_view(snap, binding)
    meta = trusted_server_retry(read_json(path.with_name(path.name + ".refresh.json")) or {})
    if provider == "grok":
        snap, meta = grok_display(snap, meta)
    error = snap.get("error")
    # Reader renewal does not establish the desktop app's login state. An endpoint throttle also says nothing about inference capacity.
    # Keep the exact fetch failure available, but describe this as unavailable
    # usage in the installed UI instead of asking the user to sign out/in.
    fetch_error = error if name == "Claude" else None
    if name == "Claude" and error in ("sign_in_required", "sign_in_expired", "rate_limited"):
        error = "usage_unavailable"
    card = {
        "name": name,
        "read_at": read_at,
        "fetched_at": snap.get("fetched_at"),
        "error": error,
        "fetch_error": fetch_error,
        "retry_at": snap.get("retry_at"),
        "source": snap.get("credential_source") if snap.get("source") == "usage_api" and snap.get("credential_source") else snap.get("source"),
        "five_hour": touch_meter(snap.get("five_hour_percent"), snap.get("five_hour_end"), when="clock"),
        "seven_day": touch_meter(snap.get("percent"), snap.get("period_end"), when=weekly_when, weekly=True,
                                 grok_weekly=provider == "grok"),
    }
    if provider != "grok":
        card["active_account"] = binding
    if provider == "claude": meta = normalize_recovery(meta, snap)
    interval = poll_interval(snap, meta, provider=provider)
    card["recovery_state"] = "recovering" if provider == "claude" and recovering(meta) else "normal"
    card["recovery_successes"] = int(number(meta.get("recovery_successes")))
    # The pace the reader is allowed now: the target, or the learned spacing while Claude recovers.
    pace = recovery_interval(meta, interval) if card["recovery_state"] == "recovering" else interval
    card["request_interval_seconds"] = pace
    attempts = recorded_attempts(meta)
    card["diagnostics"] = {k: meta[k] for k in ("current_failure", "last_failure") if k in meta}
    if "attempts" in meta:
        card["diagnostics"]["attempts"] = attempts
    card["poll_interval_seconds"] = pace
    card["next_refresh_at"] = provider_deadline(snap, meta, interval)
    card["request"] = REQUESTS.get(provider) or {"reason": "cache-only" if CACHE_ONLY else REFRESH_REASON,
                                                  "attempted": False, "deferred_by": None, "deferred_until": None}
    last_attempt = attempts[-1] if attempts else {}
    card["server_retry_at"] = meta.get("server_retry_at")
    card["last_http_status"] = last_attempt.get("http_status")
    card["last_attempt_completed_at"] = last_attempt.get("completed_at")
    card["last_attempt_started_at"] = meta.get("last_attempt_started_at")
    windows = ("five_hour", "seven_day")
    if provider == "grok":
        card.pop("five_hour")
        windows = ("seven_day",)
        card["sign_in_changed"] = bool(snap.get("sign_in_changed"))
        card["sign_in_configured"] = snap.get("sign_in_configured", True)
        if snap.get("sign_in_unavailable"):
            card["next_refresh_at"] = max(card["next_refresh_at"], time.time() + 120)
    sources = set()
    for window in windows:
        card[window]["fetched_at"] = snap.get(window + "_fetched_at")
        card[window]["observed_at"] = snap.get(window + "_observed_at")
        card[window]["freshness_basis"] = snap.get(window + "_freshness_basis", "unknown")
        card[window]["reading_source"] = snap.get(window + "_reading_source", "cache")
        retained = provider == "grok" and bool(error or meta.get("current_failure"))
        card[window]["is_fresh"] = window_fresh(snap, window, fresh_limit(pace)) and not retained
        account = snap.get(window + "_account")
        card[window]["warning_account"] = account if account and account == snap.get("active_account") else None
        reasons = last_attempt.get("window_reasons")
        card[window]["unavailable_reason"] = reasons.get(window) if isinstance(reasons, dict) else None
        for field in ("reading_source", "freshness_basis"):
            if not isinstance(card[window][field], str):
                card[window][field] = "unknown"
                card[window]["is_fresh"] = False
        sources.add(card[window]["reading_source"])
    card["reading_source"] = next(iter(sources)) if len(sources) == 1 else "mixed"
    if provider == "grok":
        card["products"] = grok_products(snap, card["seven_day"])
    return card


def finite_json(value):
    if isinstance(value, dict):
        return {k: finite_json(v) for k, v in value.items()}
    if isinstance(value, list):
        return [finite_json(v) for v in value]
    if type(value) in (int, float) and number(value, None) is None:
        return None
    return value


def render_slots(payload: dict, home: Path, trigger: str) -> None:
    """Selected providers retain the original top-level slot keys."""
    if not CACHE_ONLY and SELECTED_PROVIDER != "grok":
        remember_claude_limits(payload.get("rate_limits"), payload)
    # Every write of this run happens first, then the stamp, then the card reads: a write by
    # another process after the stamp changes the folder's stamp, so the app re-reads it.
    if SELECTED_PROVIDER in ("all", "claude"):
        claude_weekly_snapshot(trigger)
    if SELECTED_PROVIDER in ("all", "codex"):
        codex_weekly_snapshot(home, trigger)
    if SELECTED_PROVIDER in ("all", "grok"):
        grok_weekly_snapshot(home)
    stamp = cache_stamp()
    grok = grok_weekly_snapshot(home, acquire=False) if SELECTED_PROVIDER in ("all", "grok") else None
    cards = {}
    if SELECTED_PROVIDER in ("all", "claude"):
        cards["week"] = touch_card("Claude", weekly_when="none")
    if SELECTED_PROVIDER in ("all", "codex"):
        cards["codex"] = touch_card("Codex", weekly_when="day")
    if SELECTED_PROVIDER in ("all", "grok"):
        cards["grok"] = touch_card("Grok", weekly_when="none", grok_snapshot=grok)
    cards["cache_stamp"] = stamp
    if DESKTOP_PENDING[0]:
        cards["desktop_pending"] = True  # the app retries shortly
    print(json.dumps(finite_json(cards), ensure_ascii=False, allow_nan=False))


def configure_refresh(argv):
    global TEST_CONFIG, TEST_CONFIG_PATH, REFRESH_REASON, CACHE_ONLY, SELECTED_PROVIDER, OS_READS_FILE, JOIN_AFTER
    global CLAUDE_USAGE_URL, CODEX_USAGE_URL, CREDITS_URL, SUBS_URL
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--provider", choices=["all", "claude", "codex", "grok"], default="all")
    parser.add_argument("--join-after", type=float)
    parser.add_argument("--cache-only", action="store_true")
    parser.add_argument("--refresh-reason", choices=["automatic", "manual", "provider-start", "wake"], default="automatic")
    parser.add_argument("--test-config")
    opts, rest = parser.parse_known_args(argv)
    if not opts.test_config and any(name.startswith("USAGE_TEST_") for name in os.environ):
        raise SystemExit("USAGE_TEST_* variables are set; they are only valid with --test-config")
    JOIN_AFTER = opts.join_after
    REFRESH_REASON, CACHE_ONLY, SELECTED_PROVIDER = opts.refresh_reason, opts.cache_only, opts.provider
    if opts.test_config:
        from urllib.parse import urlparse
        if not os.environ.get("USAGE_TEST_ROOT", "").startswith("/"):
            raise ValueError("Test mode needs USAGE_TEST_ROOT set to an absolute path")
        work = Path(os.environ["USAGE_TEST_ROOT"]).resolve()

        def isolated(raw, label):
            """An absolute path that resolves strictly under USAGE_TEST_ROOT."""
            if not isinstance(raw, str) or not Path(raw).is_absolute():
                raise ValueError(f"Test {label} must be an absolute path")
            resolved = Path(raw).resolve()
            if resolved == work or not resolved.is_relative_to(work):
                raise ValueError(f"Test {label} must be isolated under USAGE_TEST_ROOT")
            return resolved

        TEST_CONFIG_PATH = isolated(opts.test_config, "config file")
        TEST_CONFIG = json.loads(TEST_CONFIG_PATH.read_text())
        optional_urls = ("claude_token_url",) if TEST_CONFIG.get("claude_store_file") else ()
        optional_urls += tuple(key for key in ("grok_url", "grok_subscription_url") if key in TEST_CONFIG)
        if (TEST_CONFIG.get("grok_token") or TEST_CONFIG.get("grok_home")) and "grok_url" not in TEST_CONFIG:
            raise ValueError("Test Grok credentials require a loopback endpoint")
        for name in ("claude_url", "codex_url") + optional_urls:
            url = TEST_CONFIG[name]
            parsed = urlparse(url)
            if parsed.scheme != "http" or not ipaddress.ip_address(parsed.hostname).is_loopback:
                raise ValueError("Test endpoints must be literal HTTP loopback addresses")
        if isolated(TEST_CONFIG.get("cache_dir"), "cache") == PRODUCTION_CACHE.resolve():
            raise ValueError("Test cache must be isolated and absolute")
        if TEST_CONFIG.get("codex_app_server"):
            isolated(TEST_CONFIG["codex_app_server"], "Codex app-server fixture")
        if TEST_CONFIG.get("claude_desktop_history"):
            isolated(TEST_CONFIG["claude_desktop_history"], "Claude Desktop history")
        reads_file = isolated(TEST_CONFIG["os_reads_file"], "OS read counts") if TEST_CONFIG.get("os_reads_file") else None
        if TEST_CONFIG.get("grok_home"):
            home = isolated(TEST_CONFIG["grok_home"], "Grok home")
            isolated(str(home / "auth.json"), "Grok sign-in")
        if TEST_CONFIG.get("claude_store_file"):
            isolated(TEST_CONFIG["claude_store_file"], "sign-in store")
            home = isolated(TEST_CONFIG.get("claude_home"), "Claude home")
            # Renewal also locks <claude_home>.lock beside the home.
            isolated(str(home) + ".lock", "refresh lock")
            isolated(str(home / ".oauth_refresh.lock"), "refresh lock")
        CLAUDE_USAGE_URL, CODEX_USAGE_URL = TEST_CONFIG["claude_url"], TEST_CONFIG["codex_url"]
        CREDITS_URL = TEST_CONFIG.get("grok_url", "")
        SUBS_URL = TEST_CONFIG.get("grok_subscription_url", "")
        OS_READS_FILE = reads_file
    return rest


def render_compact(payload: dict, home: Path, trigger: str, fmt: str, slot: str) -> None:
    items = collect_compact(payload, home, trigger)
    if slot != "all":
        items = [item for item in items if item[0] == slot]
    if fmt == "btt":
        if not items:
            print(json.dumps({"text": "", "font_color": "0,0,0,0", "background_color": "0,0,0,0"}))
            return
        text = "  |  ".join(item[1] for item in items)
        color = worse_color([item[2] for item in items])
        print(
            json.dumps(
                {
                    "text": text,
                    "font_color": btt_rgba(color),
                    "font_size": 13,
                    "background_color": btt_rgba(color, background=True),
                },
                ensure_ascii=False,
            )
        )
        return
    if not items:
        return
    if fmt == "plain":
        print(" │ ".join(item[1] for item in items))
        return
    sep = " \033[90m│\033[0m "
    print(sep.join(ansi_wrap(item[1], item[2]) for item in items))


def caller_for(fmt: str) -> str:
    """The Touch Bar reads `--format slots`; every other format is a terminal status line."""
    return "touchbar" if fmt == "slots" else "statusline"


def main() -> None:
    try:
        run()
    finally:
        if OS_READS_FILE is not None:
            write_cache(OS_READS_FILE, OS_READS)


def run() -> None:
    global CALLER
    fmt, slot = parse_cli(configure_refresh(sys.argv[1:]))
    CALLER = caller_for(fmt)
    if TEST_CONFIG is not None and TEST_CONFIG.get("caller") in ("touchbar", "statusline"):
        CALLER = TEST_CONFIG["caller"]  # test mode needs --format slots; this stands in for a terminal caller
    guarded_tui = TEST_CONFIG is not None and fmt == "tui"
    if fmt != "slots" and not guarded_tui and any(arg.split("=", 1)[0] in (
            "--provider", "--cache-only", "--refresh-reason", "--test-config") for arg in sys.argv[1:]):
        raise SystemExit("Provider/cache/test options require --format slots")
    payload = load_stdin()
    if guarded_tui and (CACHE_ONLY or SELECTED_PROVIDER != "grok" or not looks_like_grok(payload) or looks_like_claude(payload)
                        or isinstance(payload.get("rate_limits"), dict) and payload["rate_limits"]):
        raise SystemExit("Guarded TUI requires --provider grok and a Grok statusline payload")
    trigger = payload.get("trigger") if isinstance(payload.get("trigger"), str) else "state"
    home = grok_home()
    if fmt == "slots":
        render_slots(payload, home, trigger)
        return
    if fmt != "tui":
        render_compact(payload, home, trigger, fmt, slot)
        return
    sep = " \033[90m│\033[0m "
    bits = usage_segments(payload, home, trigger) + session_segments(payload)
    print(sep.join(bits))


if __name__ == "__main__":
    main()
