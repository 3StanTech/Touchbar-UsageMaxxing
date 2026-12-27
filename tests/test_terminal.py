"""Real command and MCP traffic against a temporary home and synthetic readings."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
from datetime import datetime, timezone
import re
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as folder:
    home = Path(folder)
    link = home / ".local/bin/usage-touchbar-statusline"
    link.parent.mkdir(parents=True)
    link.symlink_to(ROOT / "statusline/statusline.sh")
    cache = home / "Library/Application Support/UsageTouchBar/cache"
    cache.mkdir(parents=True)
    env = {"HOME": folder, "PATH": os.environ["PATH"], "GROK_HOME": str(home / ".grok")}

    def run(payload, *args):
        return subprocess.run([sys.executable, str(ROOT / "statusline/terminal.py"), *args],
                              input=payload, env=env, capture_output=True, text=True,
                              check=True, timeout=8).stdout

    def command(payload):
        raw = run(json.dumps(payload))
        row = re.sub(r"\x1b\[[\d;]+m", "", raw.rstrip("\n"))
        assert len(row) == 50, repr(row)
        return row

    now = time.time()
    end = now + 750
    weekly = now + 4 * 86400 + 13 * 3600 + 1800
    limits = {"five_hour": {"used_percentage": 85, "resets_at": end},
              "seven_day": {"used_percentage": 24, "resets_at": weekly}}
    expected = "5h ███▍  85%   12m │ 7d █···  24% 4d13h │ ctx  36%"
    assert command({"rate_limits": limits, "context_window": {"used_percentage": 36}}) == expected
    assert json.loads((cache / "statusline-claude-weekly.json").read_text())["percent"] == 24
    for pct, shown, color in [(69.9,69,"95;227;140"),(70,70,"255;206;96"),(79.9,79,"255;206;96"),
                              (80,80,"255;113;110"),(99.9,99,"255;113;110"),(100,100,"255;113;110")]:
        payload = {"rate_limits":{"seven_day":{"used_percentage":pct,"resets_at":time.time()+45150}}}
        raw = run(json.dumps(payload))
        assert f"38;2;{color}m {shown:3}%" in raw and "12h" in raw, repr(raw)
    partial = command({"rate_limits": {"five_hour": {"used_percentage": 0}}})
    assert "  0%" in partial and partial.endswith("7d    —    —     — │ ctx    —")
    for key in ("resets_at", "resetsAt"):
        for reset in (now - 60, 0, False, ""):
            expired = command({"rate_limits": {"five_hour": {"used_percentage": 95, key: reset},
                                               "seven_day": limits["seven_day"]}})
            assert "95%" not in expired and "24% 4d13h" in expired

    # Hold the real fetch lock so the reader only sees the synthetic cache.
    (home / ".grok").mkdir()
    (home / ".grok/auth.json").write_text(json.dumps({"fixture": {"key": "test-only"}}))
    grok = {"trigger": "state", "context_window": {"context_tokens": 118000, "context_window_size": 256000}}
    with (cache / "statusline-weekly.json.fetch.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        snapshot = {"credential_binding": hashlib.sha256(b"test-only").hexdigest(),
                    "period_end": datetime.fromtimestamp(weekly, timezone.utc).isoformat(),
                    "percent": 1, "fetched_at": now}
        path = cache / "statusline-weekly.json"
        path.write_text(json.dumps(snapshot))
        assert command(grok) == " " * 21 + "7d ···· 1.0% 4d13h │ ctx  46%"
        path.write_text(json.dumps(dict(snapshot, percent=None, terminal_percent=0)))
        assert command(grok).endswith("7d    —    — 4d13h │ ctx  46%")
        for other in (0, 50):
            path.write_text(json.dumps(dict(snapshot, percent=None, period_end=None,
                                            terminal_percent=other, terminal_period_end=snapshot["period_end"])))
            assert command(grok).endswith("7d    —    —     — │ ctx  46%")

    addon = {"limit_id": "review", "primary_limit": {"window_minutes": 300, "used_percent": 91}}
    plan = {"limit_id": "codex", "secondary_limit": {"window_minutes": 300, "used_percent": 85,
            "resets_at": end}, "primary_limit": {"window_minutes": 10080, "used_percent": 24,
            "resets_at": weekly}}
    def read(plans, ctx):
        state = {"account": {"rate_limits": plans}, "thread": {"usage": {"context": ctx}}}
        return ("resources/read", {"uri": "ui://usage-terminal/footer",
                                  "_meta": {"com.openai/codex-statusline-state": state}})

    calls = [("initialize", {}), ("tools/list", {}), read([addon, plan], {"used_percentage": 36}),
             read([addon], {"used_percentage": 0}), read([], {}),
             read([{"limit_id": "codex", "primary_limit": {"used_percent": 100, "window_minutes": 300,
                    "resets_at": now + 17980}}], {"used_percentage": 100})]
    results = run("".join(json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": p}) + "\n"
                          for i, (method, p) in enumerate(calls)), "--codex")
    replies = [json.loads(s)["result"] for s in results.splitlines()]
    entry = replies[1]["tools"][0]["_meta"]["openai/ui"]["entrypoints"][0]
    assert entry == {"type": "statusline", "resourceUri": calls[2][1]["uri"]}
    rows = []
    for reply in replies[2:]:
        tree = json.loads(reply["contents"][0]["text"])
        rows.append("".join(child["children"][0] for child in tree["children"]))
        assert len(rows[-1]) == 50, rows[-1]
    assert rows[0] == expected
    assert "91%" not in rows[1] and rows[1].endswith("ctx   0%")
    assert "%" not in rows[2]
    assert "████ 100% 4h59m" in rows[3] and rows[3].endswith("ctx 100%")
    print("PASS · 50 columns, native usage, weekly only, multiple MCP snapshots, full and missing data")
