#!/usr/bin/env python3
"""One 50-column usage line for command-based terminals and Codex's MCP footer."""
from __future__ import annotations

import json
import sys
from importlib.machinery import SourceFileLoader
from pathlib import Path
from types import ModuleType

# The installer's space-free link follows reader upgrades. Never write into the app.
sys.dont_write_bytecode = True
reader = ModuleType("usage_reader")
SourceFileLoader(reader.__name__, str(Path.home() / ".local/bin/usage-touchbar-statusline")).exec_module(reader)
reader.CALLER = "statusline"

COLORS = {"31": "#ff716e", "33": "#ffce60", "32": "#5fe38c"}
LABEL, DIM, CLOCK, CONTEXT, BRIGHT = "#bbc2cc", "#626d7c", "#d4d7dd", "#a2b3c6", "#ebf3ff"
URI = "ui://usage-terminal/footer"


def context_percent(ctx):
    if not isinstance(ctx, dict):
        return None
    pct = reader.usage_window_percent(ctx)
    if pct is None:
        used = ctx.get("context_tokens", ctx.get("used_tokens"))
        size = ctx.get("context_window_size")
        if type(used) is int and type(size) is int and 0 <= used <= size and size > 0:
            pct = 100 * used / size
    return pct


def segments(five, week, context):
    """Yield (text, color, bold). Only Grok omits the first window altogether."""
    for label, window in (("5h", five), ("7d", week)):
        if window is None:
            yield " " * 21, LABEL, False
            continue
        pct, reset = window
        yield label + " ", LABEL, False
        end = reader.period_end_iso(reset, 604800 if label == "7d" else 18000)
        # A supplied reset in the past invalidates that window's cached usage.
        # A missing reset alone need not hide an independently reported percent.
        if (reset is not None and end is None) or type(pct) not in (float, int) or not 0 <= pct < 1000:
            yield "   —    —", LABEL, False
        else:
            color = COLORS[reader.bar_color(pct, weekly=label == "7d")]
            units = min(32, round(pct * 32 / 100))
            whole, part = divmod(units, 8)
            fill = "█" * whole + (reader.PARTIAL[part] if part else "")
            if fill:
                yield fill, color, False
            if len(fill) < 4:
                yield "·" * (4 - len(fill)), DIM, False
            shown = f"{pct:.1f}" if 0 < pct < 9.95 else reader.whole_percent(min(999, pct), weekly=label == "7d")
            yield f" {shown:>3}%", color, True
        left = reader.compact_reset(end) if end else None
        if left and len(left) > 5:
            left = reader.compact_reset_short(end)
        yield " " + (left or "—").rjust(5), CLOCK, False
        yield " │ ", DIM, False
    yield "ctx ", CONTEXT, False
    yield f"{context:3.0f}%" if context is not None else "   —", BRIGHT, True


def command_line(payload):
    ctx = context_percent(payload.get("context_window"))
    trigger = payload.get("trigger", "state")
    if reader.looks_like_grok(payload) and not reader.looks_like_claude(payload):
        # The detailed terminal mode also admits monthly and inferred usage.
        # The fixed 7d field needs the reader's measured, account-bound week.
        snap = reader.grok_footer_snapshot(reader.grok_home(), trigger)
        return segments(None, (snap.get("percent"), snap.get("period_end")), ctx)

    limits = payload.get("rate_limits")
    if isinstance(limits, dict) and any(isinstance(limits.get(k), dict) for k in ("five_hour", "seven_day")):
        reader.remember_claude_limits(limits, payload)

        def native(key):
            w = limits.get(key)
            if not isinstance(w, dict):
                return None, None
            reset = w.get("resets_at")
            return reader.usage_window_percent(w), w.get("resetsAt") if reset is None else reset

        return segments(native("five_hour"), native("seven_day"), ctx)
    snap = reader.claude_weekly_snapshot(trigger) if reader.looks_like_claude(payload) else {}
    snap = snap or {}
    return segments((snap.get("five_hour_percent"), snap.get("five_hour_end")),
                    (snap.get("percent"), snap.get("period_end")), ctx)


def ansi(parts):
    for text, color, bold in parts:
        rgb = bytes.fromhex(color[1:])
        code = ";".join(map(str, rgb))
        yield f"\033[{1 if bold else 0};38;2;{code}m{text}\033[0m"


def codex_tree(state):
    # Do not confuse add-on allowances (e.g. code review) with the main plan.
    limits = (state.get("account") or {}).get("rate_limits") or []
    plan = next((r for r in limits if r.get("limit_id") == "codex"), {})
    windows = {}
    for key in ("primary_limit", "secondary_limit"):
        w = plan.get(key) or {}
        windows[w.get("window_minutes")] = (w.get("used_percent"), w.get("resets_at"))
    usage = (state.get("thread") or {}).get("usage") or {}
    parts = segments(windows.get(300, (None, None)), windows.get(10080, (None, None)),
                     context_percent(usage.get("context")))
    return {"type": "text", "props": {"preserveWhitespace": True}, "children": [
        {"type": "text", "props": {"color": color, "weight": "bold" if bold else "normal",
                                   "preserveWhitespace": True}, "children": [text]}
        for text, color, bold in parts
    ]}


def respond(method, params):
    if method == "initialize":
        return {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}, "resources": {}},
                "serverInfo": {"name": "usage-terminal", "version": "1.0"}}
    if method == "ping":
        return {}
    if method == "tools/list":
        return {"tools": [{"name": "statusline", "title": "Usage · Quiet track",
                           "description": "Display quota and context usage in the terminal footer.",
                           "inputSchema": {"type": "object", "properties": {}},
                           "_meta": {"openai/ui": {"entrypoints": [
                               {"type": "statusline", "resourceUri": URI}]}}}]}
    if method == "tools/call" and params.get("name") == "statusline":
        return {"content": [{"type": "text", "text": URI}]}
    if method == "resources/list":
        return {"resources": [{"name": "footer", "uri": URI, "mimeType": "application/json"}]}
    if method == "resources/templates/list":
        return {"resourceTemplates": []}
    if method == "resources/read" and params.get("uri") == URI:
        state = params.get("_meta", {}).get("com.openai/codex-statusline-state", {})
        return {"contents": [{"uri": URI, "mimeType": "application/json",
                              "text": json.dumps(codex_tree(state), ensure_ascii=False)}]}
    if method in ("resources/read", "tools/call"):
        raise ValueError
    raise KeyError


def serve():
    for line in sys.stdin.buffer:
        reply = {"jsonrpc": "2.0", "id": None}
        try:
            request = json.loads(line)
            if not isinstance(request, dict) or not isinstance(request.get("method"), str):
                reply["error"] = {"code": -32600, "message": "Invalid request"}
            elif "id" not in request:
                continue
            else:
                reply["id"] = request["id"]
                reply["result"] = respond(request["method"], request.get("params", {}))
        except json.JSONDecodeError:
            reply["error"] = {"code": -32700, "message": "Parse error"}
        except KeyError:
            reply["error"] = {"code": -32601, "message": "Method not found"}
        except (TypeError, ValueError, AttributeError, OverflowError):
            reply["error"] = {"code": -32602, "message": "Invalid parameters"}
        print(json.dumps(reply), flush=True)


if __name__ == "__main__":
    if sys.argv[1:] == ["--codex"]:
        serve()
    elif not sys.argv[1:]:
        print("".join(ansi(command_line(reader.load_stdin()))))
    else:
        raise SystemExit("usage: usage-terminal [--codex]")
