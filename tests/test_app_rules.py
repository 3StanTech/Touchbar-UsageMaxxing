#!/usr/bin/env python3
"""App rules through the real built verification executable (no Touch Bar or GUI needed):
limit-notification eligibility and its restart ledger, monitoring-gap warnings, the
Touch Bar health label and menu line for each reader state, the meter tiles and provider
pages for each strip state, tile taps and pages in the running app, recovering-Claude taps,
and the JSONL app log.

Run: USAGE_TEST_ROOT=<dir> python3 test_app_rules.py --app <verification .app under root> --out <dir under root>
"""
import argparse, json, os, plistlib, re, subprocess, sys, time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from fixture_usage import Fixture, guard, iso  # noqa: E402

p = argparse.ArgumentParser(); p.add_argument('--app', required=True); p.add_argument('--out', required=True); a = p.parse_args()
APP, OUT = guard(a.app), guard(a.out)
OUT.mkdir(parents=True, exist_ok=True)
assert plistlib.loads((APP / 'Contents/Info.plist').read_bytes())['CFBundleIdentifier'] == 'local.agents.usagetouchbar.provider-verification', 'verification bundle required'
EXE = APP / 'Contents/MacOS/UsageTouchBar'
results = []


def check(name, condition, detail=None):
    results.append({'case': name, 'result': 'pass' if condition else 'fail', **({'detail': detail} if not condition else {})})


def run(flag, data, tag):
    root = OUT / tag; root.mkdir(parents=True, exist_ok=True)
    inp, out = root / 'input.json', root / 'output.json'
    inp.write_text(json.dumps(data))
    r = subprocess.run([str(EXE), '--' + flag, str(inp), str(out)], capture_output=True, text=True, timeout=20)
    return r, (json.loads(out.read_text()) if r.returncode == 0 else None)


# Limit notifications: 90 % five-hour / 98 % weekly from fresh measured readings only.
now = time.time(); cases = []; expected = []; counter = 0


def add(name, expected_schedule=True, expected_eligible=None, **changes):
    global counter
    counter += 1
    window = {'provider': 'claude', 'kind': 'five_hour', 'percent': 90, 'reset': now + 3600 + counter * 3, 'acquired': now, 'basis': 'api_acquisition', 'interval': 30, 'fresh': True, 'account': 'test-account'}
    window.update(changes)
    cases.append({'case': name, 'now': now, 'window': window})
    expected.append((expected_schedule, expected_schedule if expected_eligible is None else expected_eligible))


for provider in ['claude', 'codex']:
    for kind, values in [('five_hour', [87.99, 88, 89.99, 90, 100]), ('seven_day', [96.99, 97, 97.99, 98, 100])]:
        for pct in values: add(f'{provider}/{kind}/{pct}', pct >= (90 if kind == 'five_hour' else 98), provider=provider, kind=kind, percent=pct)
reset = now + 7200
add('high startup/jump', reset=reset); add('restart persisted dedup', False, True, reset=reset)
add('independent weekly window', kind='seven_day', percent=98, reset=reset); add('independent other provider', provider='codex', reset=reset)
add('one-second drift', False, True, reset=reset + 1)
add('same reset on a different account', reset=reset, account='another-account')
add('unknown account', False, False, account=None)
add('matched Desktop acquisition', reset=reset + 5, basis='desktop_acquisition')
add('Desktop acquisition without a reset', False, False, reset=None, basis='desktop_acquisition')
add('genuine new period', reset=reset + 5400)
for status, name in [(0, 'permission undetermined'), (1, 'permission denied'), (2, 'authorized'), (3, 'provisional')]:
    add(name, status in (2, 3), True); cases[-1]['authorization'] = status
for name, changes in [('stale', {'fresh': False}), ('age exceeds fast allowance', {'acquired': now - 36}), ('age exceeds normal allowance', {'acquired': now - 66, 'interval': 60}),
                      ('future', {'acquired': now + 1}), ('unknown native age', {'acquired': None, 'basis': 'unverified_native_receipt'}), ('reset missing', {'reset': None}),
                      ('window ended', {'reset': now}), ('unknown percentage', {'percent': None}), ('unknown source', {'basis': 'unknown'}), ('invalid provider', {'provider': 'other'})]:
    add(name, False, **changes)
add('fast freshness boundary', acquired=now - 35); add('normal freshness boundary', interval=60, acquired=now - 65)
# S4: warnings follow the reader's allowed pace, capped at the 5-minute freshness target.
add('pace 120, 100 s old', interval=120, percent=91, acquired=now - 100); add('pace 120, 126 s old', False, interval=120, percent=91, acquired=now - 126)
add('pace 480, 290 s old', interval=480, percent=91, acquired=now - 290); add('pace 480, 301 s old', False, interval=480, percent=91, acquired=now - 301)
add('pace 0 rejected', False, interval=0, acquired=now - 1)
r, actual = run('notification-rules', {'cases': cases}, 'notification-rules')
ok = actual is not None and [row['case'] for row in actual] == [c['case'] for c in cases]
for row, (schedule, eligible) in zip(actual or [], expected):
    ok = ok and row['schedules'] == schedule and row['eligible'] == eligible
check(f'limit notification rules ({len(cases)} cases)', ok, r.stderr or actual)
(OUT / 'notification-rules/rules-ledger.json').write_text('{corrupt')
r, repaired = run('notification-rules', {'cases': cases}, 'notification-rules')
aside = sorted((OUT / 'notification-rules').glob('rules-ledger.json.corrupt-*'))
outcome = lambda rows: [(row['case'], row['eligible'], row['schedules']) for row in rows or []]
check('corrupt notification ledger is moved aside and replaced',
      repaired is not None and actual is not None and len(aside) == 1 and aside[0].read_text() == '{corrupt'
      and repaired[0].get('repaired') == aside[0].name and outcome(repaired) == outcome(actual), r.stderr or repaired)
# A second repair in the same second as an earlier copy (a quick restart) must not collide with
# it. Every seconds-only name the repair could pick around now is taken already, so a name without
# the random part would fail whatever the clock does.
import time as _time
taken = {f'rules-ledger.json.corrupt-{int(_time.time()) + d}': f'{{earlier {d}' for d in range(-2, 30)}
for name, body in taken.items(): (OUT / 'notification-rules' / name).write_text(body)
(OUT / 'notification-rules/rules-ledger.json').write_text('{corrupt again')
r, again = run('notification-rules', {'cases': cases}, 'notification-rules')
asides = {f.name: f.read_text() for f in (OUT / 'notification-rules').glob('rules-ledger.json.corrupt-*')}
check('a repeated repair in the same second does not collide with an earlier copy',
      again is not None and asides.get(again[0].get('repaired')) == '{corrupt again' and again[0].get('repaired') not in taken
      and all(asides.get(name) == body for name, body in taken.items()) and outcome(again) == outcome(actual),
      r.stderr or again)
legacy_id = f'usage-limit.claude.five_hour.{int(reset)}'
old_schedule = now - 30
legacy_cases = [
    {'case': 'legacy drift suppressed', 'now': now,
     'window': dict(cases[20]['window'], reset=reset + 1)},
    {'case': 'corrected period remains active after original reset', 'now': int(reset) + .5,
     'window': dict(cases[20]['window'], reset=int(reset) + 1, acquired=int(reset) - .5)},
    {'case': 'after actual rollover', 'now': reset + 2,
     'window': dict(cases[20]['window'], reset=reset + 3600, acquired=reset + 2)},
]
r, rows = run('notification-rules', {'cases': legacy_cases, 'seed': {
    'version': 1, 'scheduled': {legacy_id: old_schedule}}}, 'legacy-limit')
ledger = json.loads((OUT / 'legacy-limit/rules-ledger.json').read_text()) if rows else {}
check('legacy reset identity suppresses drift, allows genuine rollover and keeps original time',
      rows is not None and [row['schedules'] for row in rows] == [False, False, True]
      and ledger['scheduled'].get(legacy_id) == old_schedule, r.stderr or rows)


uncertain = dict(cases[20]['window'], reset=reset)
r, rows = run('notification-rules', {'seed': {
    'version': 2, 'scheduled': {}, 'intents': {legacy_id: now - 1}, 'nativeSeen': {}, 'delivery': {},
    'warningAccounts': {legacy_id: 'test-account'}, 'episodes': {}, 'readings': {},
}, 'cases': [
    {'case': 'interrupted send suppresses repeat', 'now': now, 'window': uncertain},
    {'case': 'another account can warn', 'now': now, 'window': dict(uncertain, account='different-account')},
    {'case': 'genuine rollover can warn', 'now': reset + 2,
     'window': dict(uncertain, acquired=reset + 2, reset=reset + 3600)},
]}, 'interrupted-send')
check('durable send intent prevents a repeat with no surviving native record',
      rows is not None and [row['schedules'] for row in rows] == [False, True, True], r.stderr or rows)

# Monitoring-gap warnings: three active minutes without fresh data near a limit, once per outage.
base = {'provider': 'claude', 'kind': 'five_hour', 'percent': 88, 'reset': now + 3600, 'acquired': now - 180, 'basis': 'api_acquisition', 'interval': 30, 'fresh': False, 'account': 'test-account'}
cases, expected = [], []


def gap(name, scheduled, windows=None, **changes):
    row = {'case': name, 'now': now, 'active_age': 180, 'authorized': True, 'windows': [base] if windows is None else windows}
    row.update(changes); cases.append(row); expected.append(scheduled)


# Real receipt provenance before a gap. Only activeAccount is known.
native = dict(base, percent=90, account=None, activeAccount=base['account'],
              basis='unverified_native_receipt', acquired=None)
def monitor_step(seconds, windows, active=180):
    return dict(case=str(seconds), now=now+seconds, active_age=active, authorized=True, windows=windows)

trusted = dict(base, percent=89, acquired=now)
r, history = run('monitoring-rules', {'cases': [
    monitor_step(0, [trusted]), monitor_step(15, [native]), monitor_step(181, [native]),
    monitor_step(183, [], 0), monitor_step(364, [trusted]),
    monitor_step(365, [dict(native, activeAccount='another-account')])]}, 'native-before-gap')
check('native receipt preserves trusted evidence until a confirmed account change',
      history and [len(row['scheduled']) for row in history] == [0,0,1,0,0,0]
      and history[1]['ledger']['readings']['claude/five_hour']['percent'] == 89
      and not history[-1]['ledger']['readings'], r.stderr or history)

for permission_first in (True, False):
    first = monitor_step(181, [] if permission_first else [trusted])
    first['authorized'] = permission_first
    r, history = run('monitoring-rules', {'seed': {'version': 1, 'scheduled': {}}, 'cases': [
        monitor_step(0, [trusted]), first, monitor_step(182, [trusted]),
        monitor_step(183, []), monitor_step(364, [trusted])]}, f'startup-{permission_first}')
    check(f'gap waits for permission and resolved card, survives restart (permission first={permission_first})',
          history and [len(row['scheduled']) for row in history] == [0, 0, 1, 0, 0]
          and history[3]['ledger']['episodes']['claude']['sent'], r.stderr or history)

gap('179.999 active grace', 0, [base], active_age=179.999)
gap('denied permission', 0, authorized=False)
gap('idle cancels warning', 0, active_age=None)
gap('180 boundary sends one', 1)
gap('restart/permission/focus preserve sent', 0)
gap('same acquisition replay', 0, [base])
gap('partial other window does not recover five', 0, [dict(base, kind='seven_day', percent=20, acquired=now)])
gap('future acquisition rejected', 0, [dict(base, percent=1, acquired=now + 1)])
gap('native update does not erase evidence', 0, [dict(base, percent=1, basis='unverified_native_receipt', acquired=None)])
gap('low trusted acquisition closes episode', 0, [dict(base, percent=10, acquired=now)])
gap('later near reading gets new outage', 1, [dict(base, acquired=now + 1)], now=now + 181)
r, rows = run('monitoring-rules', {'seed': {'version': 1, 'scheduled': {'usage-limit.claude.five_hour.legacy': now}}, 'cases': cases}, 'monitoring-episode')
ok = rows is not None and [row['case'] for row in rows] == [c['case'] for c in cases] and all(len(row['scheduled']) == n for row, n in zip(rows, expected))
ok = ok and all('usage-limit.claude.five_hour.legacy' in row['ledger']['scheduled'] for row in rows) and rows[3]['scheduled'] != rows[-1]['scheduled']
check(f'monitoring episode rules ({len(cases)} cases)', ok, r.stderr or rows)
count = 0
for provider in ['claude', 'codex']:
    for kind, threshold in [('five_hour', 88), ('seven_day', 97)]:
        for name, changes, n in [('below', {'percent': threshold - .01}, 0), ('threshold', {'percent': threshold}, 1), ('179.999 reading', {'acquired': now - 179.999}, 0),
                                 ('missing reset', {'reset': None}, 0), ('expired reset', {'reset': now}, 0), ('future reading', {'acquired': now + 1}, 0), ('missing reading', {'acquired': None}, 0)]:
            win = dict(base, provider=provider, kind=kind, percent=threshold); win.update(changes)
            r, rows = run('monitoring-rules', {'seed': {'version': 1, 'scheduled': {}}, 'cases': [{'case': name, 'now': now, 'active_age': 180, 'authorized': True, 'windows': [win]}]}, f'monitoring-{provider}-{kind}-{count}')
            check(f'monitoring boundary {provider}/{kind}/{name}', rows is not None and len(rows) == 1 and rows[0]['case'] == name and len(rows[0]['scheduled']) == n, r.stderr or rows)
            count += 1


# S4: the monitoring-gap banner waits two and a half paces, between 180 and 300 s. A reading taken at
# 60 s keeps its age when the reader slows to 120 s, but its gap follows the new pace.
near_claude = dict(base, percent=88, acquired=now - 100, interval=60)
r, rows = run('monitoring-rules', {'seed': {'version': 2, 'scheduled': {}, 'readings': {}, 'episodes': {}}, 'cases': [
    {'case': 'pace 60, 100 s', 'now': now, 'active_age': 400, 'authorized': True, 'windows': [near_claude]},
    {'case': 'pace 120, 299 s', 'now': now + 199, 'active_age': 400, 'authorized': True, 'windows': [dict(near_claude, interval=120)]},
    {'case': 'pace 120, 300 s', 'now': now + 200, 'active_age': 400, 'authorized': True, 'windows': [dict(near_claude, interval=120)]},
]}, 'monitoring-pace-claude')
check('gap banner at pace 120: none at 299 s, one at 300 s (pace taken from the latest card)',
      rows is not None and [len(row['scheduled']) for row in rows] == [0, 0, 1]
      and rows[-1]['ledger']['readings']['claude/five_hour'].get('interval') == 120, r.stderr or rows)
near_codex = dict(base, provider='codex', percent=88, acquired=now - 179.9, interval=60)
r, rows = run('monitoring-rules', {'seed': {'version': 2, 'scheduled': {}, 'readings': {}, 'episodes': {}}, 'cases': [
    {'case': 'codex pace 60, 179.9 s', 'now': now, 'active_age': 400, 'authorized': True, 'windows': [near_codex]},
    {'case': 'codex pace 60, 180 s', 'now': now + .1, 'active_age': 400, 'authorized': True, 'windows': [near_codex]},
]}, 'monitoring-pace-codex')
check('gap banner for Codex at pace 60 keeps 180 s', rows is not None and [len(row['scheduled']) for row in rows] == [0, 1], r.stderr or rows)


# Health labels: what the strip and menu say for each reader state.
def meter(pct, age, fresh=True):
    return {'pct': pct, 'end': '', 'color': '48,209,88', 'fetched_at': now - age, 'observed_at': now - age, 'freshness_basis': 'api_acquisition', 'is_fresh': fresh}


def card(failure=None, age=10, fresh=True, **extra):
    row = {'name': 'Claude', 'five_hour': meter(40, age, fresh), 'seven_day': meter(20, age, fresh), 'fetched_at': now - age, 'poll_interval_seconds': 60,
           'next_refresh_at': now + 50, 'diagnostics': {'current_failure': failure} if failure else {}}
    if failure: row.update(error='usage_unavailable', fetch_error=failure)
    row.update(extra); return row


labels = [
    ('healthy', card(), [None, None], 'up to date'),
    ('credential expired', card('sign_in_expired', 700, False), ['↻\u202f11m', '↻\u202f11m'], 'usage reader credential expired'),
    ('credential rejected', card('sign_in_expired', 700, False, last_http_status=401), ['↻\u202f11m', '↻\u202f11m'], 'endpoint rejected'),
    ('credential missing', card('sign_in_required', 700, False), ['↻\u202f11m', '↻\u202f11m'], 'usage reader credential unavailable'),
    ('local retry', card('rate_limited', 400, False, next_refresh_at=now + 245), ['↻\u202f6m', '↻\u202f6m'], 'local retry in 4m'),
    ('server retry', card('rate_limited', 400, False, server_retry_at=now + 240), ['↻\u202f6m', '↻\u202f6m'], 'server asked to wait 4m'),
    ('expired window', card(five_hour=dict(meter(90, 30, False), expired=True)), ['↻\u202f<1m', None], 'reset elapsed'),
    ('weekly only', card('partial_response', five_hour=dict(meter(92, 720, False), unavailable_reason='missing_window')),
     ['↻\u202f12m', None], 'missing from response'),
    ('Desktop with unknown reset', card(five_hour=dict(meter(45, 12), freshness_basis='desktop_acquisition')),
     ['↻\u202f<1m', None], 'Desktop reset unknown'),
    ('access denied', card('access_denied', 700, False), ['↻\u202f11m', '↻\u202f11m'], 'usage access denied'),
    ('stale without failure', card(None, 720, False), ['↻\u202f12m', '↻\u202f12m'], 'waiting for fresh usage'),
    # Fresh against the allowed pace, never past the 5-minute target, whatever the card says.
    ('pace 240, 200 s old', card(None, 200, True, poll_interval_seconds=240), [None, None], 'up to date'),
    ('pace 480, 290 s old', card(None, 290, True, poll_interval_seconds=480), [None, None], 'up to date'),
    ('pace 480, 310 s old', card(None, 310, True, poll_interval_seconds=480), ['↻\u202f5m', '↻\u202f5m'], 'waiting for fresh usage'),
    ('pace 120, 126 s old', card(None, 126, True, poll_interval_seconds=120), ['↻\u202f2m', '↻\u202f2m'], 'waiting for fresh usage'),
] + [(f'{failure}, cached reading kept', card(failure, 700, False), ['↻\u202f11m', '↻\u202f11m'], text) for failure, text in [
    ('transport_timeout', 'usage request timed out'), ('renewal_transport_timeout', 'usage request timed out'),
    ('malformed_response', 'usage response incomplete or invalid'), ('renewal_malformed_response', 'usage response incomplete or invalid'),
    ('partial_response', 'usage response incomplete or invalid'), ('operation_timeout', 'usage read timed out'),
    ('budget_timeout', 'usage read timed out'), ('app_timeout', 'usage read timed out'),
    ('network_error', 'connection failed'), ('usage_unavailable', 'usage unavailable')]] + [
    ('Grok sign-in expired, last reading kept',
     {'name': 'Grok', 'seven_day': dict(meter(30, 700, False), resets_at=now + 86400), 'fetched_at': now - 700,
      'poll_interval_seconds': 60, 'next_refresh_at': now + 120, 'error': 'sign_in_required',
      'sign_in_configured': True, 'diagnostics': {}},
     [None, '↻\u202f11m'], 'sign-in expired; showing the last reading'),
    ('Grok sign-in expired, kept week already reset',
     {'name': 'Grok', 'seven_day': dict(meter(30, 700, False), resets_at=now - 60), 'fetched_at': now - 700,
      'poll_interval_seconds': 60, 'next_refresh_at': now + 120, 'error': 'sign_in_required',
      'sign_in_configured': True, 'diagnostics': {}},
     [None, '↻\u202f11m'], 'usage reader credential unavailable'),
    ('network error, no cached reading', dict(card('network_error'), five_hour={}, seven_day={}), [None, None], 'connection failed')]
r, rows = run('health-labels', {'cases': [{'case': n, 'now': now, 'card': c} for n, c, _, _ in labels]}, 'health-labels')
check('health labels: one result per case, in order', rows is not None and [row['case'] for row in rows] == [n for n, _, _, _ in labels], r.stderr or rows)
for (name, _, ages, text), row in zip(labels, rows or [{}] * len(labels)):
    check(f'health label: {name}', row.get('ages') == ages and text in (row.get('description') or ''), r.stderr or row)
check('provider fallback when both windows are unavailable', rows is not None and rows[-1]['empty'] == '↻', rows[-1] if rows else None)


def read_events(path):
    """The app log, one JSON object per line, the older rotated file first; a line still being
    written is skipped, and a file the app renames away mid-read counts as empty for this poll."""
    rows = []
    for part in (path.with_name(path.name + ".1"), path):
        try:
            text = part.read_text()
        except FileNotFoundError:
            continue
        for line in text.splitlines():
            try:
                rows.append(json.loads(line))
            except ValueError:
                pass
    return rows


def grok_overview(*, signed_in=True, grok_active=True, expired=False):
    tag = ("grok-overview" if signed_in else "grok-unsigned") if not expired else "grok-expired"
    tag += "" if signed_in and not expired else f"-{'active' if grok_active else 'idle'}"
    fixture = Fixture(guard(APP.parent / "reader/statusline.sh"), OUT, tag)
    state = fixture.root / "state"
    state.mkdir()
    activity = fixture.root / "activity.json"
    if not signed_in:
        fixture.cfg.pop("grok_token")
        fixture.config.write_text(json.dumps(fixture.cfg))
    kept = after = None
    if expired:
        # A reading taken while the sign-in was valid, then the same sign-in expires.
        fixture.cfg.pop("grok_token")
        auth = fixture.grok_auth_file()
        auth.write_text(json.dumps({"sign-in": {"key": "synthetic-expiring", "expires_at": iso(time.time() + 3600)}}))
        kept = fixture.command("grok")["grok"]["seven_day"]["pct"]
        fixture.advance("grok", age=700)
        auth.write_text(json.dumps({"sign-in": {"key": "synthetic-expiring", "expires_at": iso(time.time() - 60)}}))
        after = fixture.command("grok", only=True)["grok"]
        kept = kept if after["seven_day"]["pct"] == kept and not after["seven_day"]["is_fresh"] else None
        fixture.count["grok"] = 0
    # Only the signed-in overview checks the rendered strip.
    activity.write_text(json.dumps([
        {"after": 0.01, "providers": ["grok"] if grok_active else []},
        *([{"after": 1.2, "snapshot": "overview-at-limit"}] if signed_in and not expired else []),
        {"after": 1.3, "health": True},
        {"after": 1.5, "tap": True},
    ]))
    fixture.rows.update(claude=(91, 100), codex=(100, 98), grok=(None, 100))
    env = os.environ | {"USAGE_TEST_STATE": str(state), "USAGE_TEST_ACTIVITY": str(activity),
                        "USAGE_TEST_CONFIG": str(fixture.config), "USAGE_TEST_READER": str(fixture.script)}
    try:
        with subprocess.Popen([str(EXE)], env=env, stdin=subprocess.DEVNULL, stderr=subprocess.PIPE) as app:
            try:
                deadline = time.monotonic() + 8
                path = state / "events.jsonl"
                events = []
                while time.monotonic() < deadline and app.poll() is None:
                    if path.is_file():
                        events = read_events(path)
                        # The tap can settle on Grok's result just before Grok's own completion row lands.
                        tap = next((i for i, row in enumerate(events) if row["event"] == "tap"), len(events))
                        if any(row["event"] == "tap-feedback" for row in events) and any(
                                row["event"] == "refresh-complete" and row["provider"] == "grok" for row in events[tap:]):
                            break
                    time.sleep(0.04)
                health_row = next((row for row in events if row["event"] == "health"), None)
                health = health_row["detail"].split(" | ")[-1] if health_row else ""
                providers = {row["provider"] for row in events if row["event"] == "refresh-complete"}
                feedback = [row["detail"] for row in events if row["event"] == "tap-feedback"]
                # For Grok the app logs the strip's own row, so week= is the percentage on screen.
                grok_done = [row["detail"] for row in events if row["event"] == "refresh-complete" and row["provider"] == "grok"]
                weeks = {float(m.group(1)) for d in grok_done if (m := re.search(r" week=(-?[\d.]+)$", d))}
                if expired:
                    # The age label the shipping parser and label rule give the reader's own kept card at the menu's moment.
                    age = re.search(r"weekly (\d+)s old", health)
                    labels = None
                    if age and after is not None:
                        _, rows = run("health-labels", {"cases": [{"case": tag, "now": health_row["time"], "card": after}]}, tag + "-labels")
                        labels = rows[0]["ages"] if rows else None
                    check(f"{'active' if grok_active else 'inactive'} expired Grok keeps the weekly percentage in its strip row and its age label",
                          kept is not None and grok_done != [] and all(d.startswith("sign_in_required ") for d in grok_done)
                          and weeks == {float(kept)} and health.startswith("Grok:")
                          and "sign-in expired; showing the last reading" in health
                          and age is not None and 700 <= int(age.group(1)) < 760
                          and labels == [None, f"↻\u202f{int(age.group(1)) // 60}m"],
                          {"kept": kept, "grok": grok_done, "health": health, "labels": labels})
                if expired and grok_active:
                    check("active expired Grok settles amber without a Grok request",
                          len(feedback) == 1 and "grok=sign_in_required" in feedback[0]
                          and fixture.count["grok"] == 0, feedback)
                elif expired:
                    check("inactive expired Grok keeps its last reading with its age and taps stay fresh",
                          kept is not None and feedback == ["fresh"] and fixture.count["grok"] == 0
                          and health.startswith("Grok:") and "sign-in expired; showing the last reading" in health
                          and age is not None and 700 <= int(age.group(1)) < 760,
                          {"feedback": feedback, "health": health, "kept": kept})
                elif signed_in:
                    check("native 621-point overview renders and Grok menu reports its reset",
                          (state / "overview-at-limit.png").is_file() and health.startswith("Grok:")
                          and "resets " in health and "5-hour" not in health
                          and re.search(r"\d{1,2}:\d{2}:\d{2}", health) is not None, health)
                    check("Grok-only startup reads all windows and a tap settles once",
                          providers == {"claude", "codex", "grok"} and len(feedback) == 1,
                          {"providers": sorted(providers), "feedback": feedback})
                    check("signed-in Grok strip row has the served weekly percentage",
                          grok_done != [] and all(d.startswith("ok ") for d in grok_done)
                          and weeks == {float(fixture.rows["grok"][1])},
                          {"grok": grok_done})
                elif grok_active:
                    check("active unsigned Grok settles amber without a Grok request",
                          len(feedback) == 1 and "grok=sign_in_required" in feedback[0]
                          and fixture.count["grok"] == 0, feedback)
                else:
                    check("inactive unsigned Grok does not suppress fresh Claude and Codex feedback",
                          feedback == ["fresh"] and fixture.count["grok"] == 0, feedback)
            finally:
                if app.poll() is None:
                    app.terminate()
                app.communicate(timeout=5)
    finally:
        fixture.close()


grok_overview()
grok_overview(signed_in=False)
grok_overview(signed_in=False, grok_active=False)
grok_overview(expired=True)
grok_overview(expired=True, grok_active=False)

# Meter tiles and provider pages: what each strip state shows, through the shipping parser and builders.
NNBSP = ' '
# A stale tile shows a bare ↻ (minutes are on the pages and in the menu); a stale Grok keeps its name.
GROK_STALE_KEEPS_NAME = True


def window(pct, age=10, fresh=True, reset=None, **extra):
    row = {'pct': pct, 'end': '', 'color': '48,209,88', 'fetched_at': now - age, 'observed_at': now - age,
           'freshness_basis': 'api_acquisition', 'is_fresh': fresh}
    if reset is not None:
        row['resets_at'] = reset
    row.update(extra)
    return row


def tcard(name, five=None, week=None, **extra):
    row = {'name': name, 'five_hour': five or {}, 'seven_day': week or {}, 'fetched_at': now - 10,
           'poll_interval_seconds': 60, 'next_refresh_at': now + 50, 'diagnostics': {}}
    row.update(extra)
    return row


WEEK_RESET = now + 4 * 86400 + 3600
typical = {
    'week': tcard('Claude', window(51, reset=now + 51 * 60 + 30), window(30, reset=WEEK_RESET)),
    'codex': tcard('Codex', window(27, reset=now + 70 * 60 + 30), window(17, reset=WEEK_RESET + 7200)),
    'grok': tcard('Grok', week=window(18, reset=WEEK_RESET + 600)),
}


def variant(**cards):
    return dict(typical, **cards)


def products(rows, bot, age=10, fresh=True):
    return {'rows': [{'product': n, 'percent': p} for n, p in rows], 'bot_percent': bot, 'fetched_at': now - age, 'is_fresh': fresh}


def grok_with(products_card, pct=18, age=10, fresh=True):
    return tcard('Grok', week=window(pct, age=age, fresh=fresh, reset=WEEK_RESET + 600), products=products_card)


strip_cases = {
    'typical': typical,
    'claude five-hour limit': variant(week=tcard('Claude', window(100, reset=now + 71 * 60 + 30), window(84, reset=WEEK_RESET))),
    'claude weekly limit': variant(week=tcard('Claude', window(64, reset=now + 51 * 60 + 30), window(100, reset=WEEK_RESET))),
    'codex weekly stale 12 min': variant(codex=tcard('Codex', window(63, reset=now + 125 * 60 + 30), window(47, age=720, fresh=False, reset=WEEK_RESET))),
    # Under a day the label counts hours, then minutes: each provider's own reset.
    'weekly resets within a day': variant(week=tcard('Claude', window(51, reset=now + 51 * 60 + 30), window(30, reset=now + 20 * 3600 + 30)),
                                          grok=tcard('Grok', week=window(18, reset=now + 45 * 60 + 30))),
    'starting up': variant(week=dict(tcard('Claude'), loading=True), codex=tcard('Codex'), grok=tcard('Grok', week=window(18, reset=now - 60))),
    'grok exact decimal': variant(grok=tcard('Grok', week=window(72.5, reset=WEEK_RESET))),
    'grok long decimal': variant(grok=tcard('Grok', week=window(72.12345678, reset=WEEK_RESET))),
    # The reader's first card after Grok's weekly reset: percentage and reset cleared, `expired` set.
    'grok reset by the reader': variant(grok=tcard('Grok', week={'pct': None, 'end': '', 'expired': True, 'fetched_at': now - 10,
                                                                 'observed_at': now - 10, 'freshness_basis': 'api_acquisition', 'is_fresh': False})),
    'codex both stale 12 min': variant(codex=tcard('Codex', window(63, age=720, fresh=False, reset=now + 3600), window(47, age=720, fresh=False, reset=WEEK_RESET))),
    'worst case: limits, Codex hours stale, Grok full': variant(
        week=tcard('Claude', window(100, reset=now + 299 * 60 + 30), window(100, reset=now + 6 * 86400 + 3 * 3600)),
        codex=tcard('Codex', window(63, age=82800, fresh=False, reset=now + 3600), window(47, age=79200, fresh=False, reset=WEEK_RESET)),
        grok=tcard('Grok', week=window(100, reset=WEEK_RESET))),
    'worst case: all three stale': variant(
        week=tcard('Claude', window(100, age=2280, fresh=False, reset=now + 3600), window(100, age=7200, fresh=False, reset=WEEK_RESET)),
        codex=tcard('Codex', window(63, age=2280, fresh=False, reset=now + 3600), window(47, age=82800, fresh=False, reset=WEEK_RESET)),
        grok=tcard('Grok', week=window(72.5, age=1500, fresh=False, reset=WEEK_RESET))),
}
page_cases = {
    'codex page': ('codex', typical),
    'claude page': ('claude', typical),
    # Recovering at 120 s: a 100 s old reading is as new as the reader is allowed, so not stale.
    'claude page at pace 120': ('claude', variant(week=tcard('Claude', window(51, age=100, reset=now + 51 * 60 + 30),
                                                             window(30, age=100, reset=WEEK_RESET), poll_interval_seconds=120))),
    'grok page with Grok Bot': ('grok', variant(grok=grok_with(products([('GrokBot', 1.0), ('GrokBuild', 3.0)], 1.0)))),
    'grok page without a Grok Bot row': ('grok', variant(grok=grok_with(products([('GrokBuild', 3.0)], 0.0)))),
    'grok page with no products': ('grok', variant(grok=grok_with(products([], 0.0)))),
    'grok page stale': ('grok', variant(grok=grok_with(products([('GrokBot', 1.0), ('GrokBuild', 3.0)], 1.0, age=1500, fresh=False), age=1500, fresh=False))),
    'grok page unavailable': ('grok', variant(grok=grok_with(None))),
    'grok page malformed products': ('grok', variant(grok=grok_with({'rows': [], 'bot_percent': '1', 'fetched_at': now, 'is_fresh': True}))),
    'grok page hides 0% products': ('grok', variant(grok=grok_with(products([('GrokBot', 2.0), ('GrokBuild', 0.0), ('GrokImagine', 4.0)], 2.0)))),
    # A long name that cannot fit gives way alone; the shorter rows after it stay, and `+1` says so.
    'grok page too many products': ('grok', variant(grok=grok_with(products(
        [('GrokBot', 1.0), ('Grok' + 'VeryLongExperimentalProductName' * 3, 2.0), ('GrokBuild', 3.0)], 1.0), pct=18))),
    # Many rows of mixed lengths across the +9 / +10 boundary: the layout settles, and the count matches.
    'grok page with many products': ('grok', variant(grok=grok_with(products(
        [('GrokBot', 1.0)] + [(f'Grok{"Wide" * (6 if i % 2 else 1)}{i}', 0.5) for i in range(14)], 1.0), pct=18))),
    # The reader called the share fresh, but it is past its freshness target by the clock now.
    'grok page share aged out': ('grok', variant(grok=grok_with(products([('GrokBot', 1.0), ('GrokBuild', 3.0)], 1.0, age=200), age=200))),
    'grok page after the reader reset it': ('grok', variant(grok=strip_cases['grok reset by the reader']['grok'])),
}
# The lower rungs of the fit ladder, on a narrower strip.
both_stale = variant(codex=tcard('Codex', window(100, age=720, fresh=False, reset=now + 3600), window(100, age=720, fresh=False, reset=WEEK_RESET)))
narrow_cases = {'codex one shared ↻ at 520 pt': (520, both_stale), 'codex segments dropped at 480 pt': (480, both_stale)}
model_input = [{'case': n, 'now': now, 'width': 621, 'cards': c} for n, c in strip_cases.items()]
model_input += [{'case': n, 'now': now, 'width': w, 'cards': c} for n, (w, c) in narrow_cases.items()]
model_input += [{'case': n, 'now': now, 'width': 621, 'cards': c, 'page': key} for n, (key, c) in page_cases.items()]
r, models = run('strip-model', {'cases': model_input}, 'strip-model')
models = {row['case']: row for row in models or []}
check('strip model: one result per case', len(models) == len(model_input), r.stderr or sorted(models))


def tiles(name):
    return {t['key']: t for t in models.get(name, {}).get('tiles', [])}


def text(parts):
    """What a group reads as, segments aside, with ordinary spacing folded; NNBSP is kept."""
    return re.sub(' +', ' ', ''.join(p for p in parts if p != '[segments]')).strip()


def marker_tones(tile, side):
    """The tone of each part that draws ↻, whatever the parts around it."""
    return [tone for part, tone in zip(tile[side], tile[side + '_tones']) if '↻' in part]


def segments(parts):
    return '[segments]' in parts


def clock(stamp):
    lt = time.localtime(stamp)
    return f"{time.strftime('%I:%M', lt).lstrip('0')}{'am' if lt.tm_hour < 12 else 'pm'}"


t = tiles('typical')
check('tiles: fixed widths 243.5/243.5/122 with 6-point gaps at 621 pt, full height',
      [(t[k]['x'], t[k]['y'], t[k]['width'], t[k]['height']) for k in ('claude', 'codex', 'grok')]
      == [(0, 0, 243.5, 30), (249.5, 0, 243.5, 30), (499, 0, 122, 30)] if t else False, t)
check('tiles: typical day fits at level 0 with names, 5H segments, countdown and days left to the weekly reset',
      t != {} and all(x['level'] == 0 and x['name_shown'] and x['fits'] for x in t.values())
      and [t[k]['name'] for k in ('claude', 'codex', 'grok')] == ['Claude', 'Codex', 'Grok']
      and segments(t['claude']['left']) and text(t['claude']['left']) == '51% 51m' and text(t['claude']['right']) == '4d 30%'
      and segments(t['codex']['left']) and text(t['codex']['left']) == '27% 1h 10m' and text(t['grok']['right']) == '4d 18%'
      and t['grok']['left'] == [] and abs(t['claude']['fill'] - 0.30) < 1e-9
      and abs(t['claude']['notch'] - (1 - (WEEK_RESET - now) / (7 * 86400))) < 1e-6, t)
t = tiles('weekly resets within a day')
check('tiles: under a day the weekly label counts hours; on narrow Grok a wider `45m` gives way to the fit ladder',
      t != {} and text(t['claude']['right']) == '20h 30%' and text(t['codex']['right']) == '4d 17%'
      and t['grok']['level'] == 1 and t['grok']['right'] == ['18%'] and all(x['fits'] for x in t.values()), t)
t = tiles('claude five-hour limit')
check('tiles: a five-hour limit shows Limit and its countdown', t != {} and text(t['claude']['left']) == 'Limit 1h 11m' and t['claude']['fits'], t.get('claude'))
t = tiles('claude weekly limit')
day = time.strftime('%a', time.localtime(WEEK_RESET))
check('tiles: a weekly limit shows Limit and its reset day (fit level 1)',
      t != {} and text(t['claude']['right']) == 'Limit ' + day and t['claude']['level'] == 1 and t['claude']['fits'], t.get('claude'))
t = tiles('codex weekly stale 12 min')
check('tiles: a stale weekly reading dims and shows a bare amber ↻',
      t != {} and t['codex']['stale'] and t['codex']['level'] == 0 and text(t['codex']['right']) == '4d 47% ↻'
      and marker_tones(t['codex'], 'right') == ['amber'] and 'usage~' in t['codex']['right_tones'] and t['codex']['fits'], t.get('codex'))
t = tiles('codex both stale 12 min')
check('tiles: each stale window shows its own ↻, with no minutes, while it fits',
      t != {} and t['codex']['level'] == 0 and text(t['codex']['left']) == '63% ↻' and text(t['codex']['right']) == '4d 47% ↻'
      and marker_tones(t['codex'], 'left') == marker_tones(t['codex'], 'right') == ['amber'] and t['codex']['fits'], t.get('codex'))
t = tiles('starting up')
check('tiles: Loading (dim), retry (amber) and Grok after its reset (7D —, no fill)',
      t != {} and t['claude']['empty'] == 'Loading' and t['claude']['empty_tone'] == 'dim'
      and t['codex']['empty'] == '↻' and t['codex']['empty_tone'] == 'amber'
      and text(t['grok']['right']) == '7D —' and t['grok']['fill'] is None and t['grok']['notch'] is None, t)
t = tiles('grok reset by the reader')
check("tiles: the reader's post-reset Grok card shows 7D — with no fill, not a retry",
      t != {} and t['grok']['empty'] is None and text(t['grok']['right']) == '7D —'
      and t['grok']['fill'] is None and t['grok']['notch'] is None, t.get('grok'))
t = tiles('grok exact decimal')
check('tiles: Grok keeps its exact decimal', t != {} and t['grok']['right'] == ['72.5%'] and t['grok']['level'] == 1 and t['grok']['name_shown'], t.get('grok'))
t = tiles('grok long decimal')
check('tiles: a longer Grok decimal is cut to one place on the tile and fits', t != {} and t['grok']['right'] == ['72.1%'] and t['grok']['fits'], t.get('grok'))
t = tiles('codex one shared ↻ at 520 pt')
check('tiles: two stale windows show one ↻, on the right (level 2)',
      t != {} and t['codex']['level'] == 2 and t['codex']['fits'] and segments(t['codex']['left'])
      and '↻' not in text(t['codex']['left']) and text(t['codex']['right']) == '100% ↻', t.get('codex'))
t = tiles('codex segments dropped at 480 pt')
check('tiles: still short of room, the 5-hour segments go (level 3)',
      t != {} and t['codex']['level'] == 3 and t['codex']['fits'] and not segments(t['codex']['left'])
      and text(t['codex']['left']) == '100%' and text(t['codex']['right']) == '100% ↻', t.get('codex'))
t = tiles('worst case: limits, Codex hours stale, Grok full')
check('tiles: worst case fits by level 4 with every name shown',
      t != {} and all(x['fits'] and x['name_shown'] and x['level'] <= 4 for x in t.values()), t)
t = tiles('worst case: all three stale')
check('tiles: all-stale worst case fits; Claude and Codex keep their names',
      t != {} and all(x['fits'] and x['level'] <= 4 for x in t.values())
      and t['claude']['name_shown'] and t['codex']['name_shown'] and t['grok']['name_shown'] == GROK_STALE_KEEPS_NAME
      and text(t['grok']['right']) == '72% ↻' and t['grok']['level'] == 2, t)


def page(name):
    return models.get(name, {}).get('page', {})


codex_card = typical['codex']
p = page('codex page')
check('Codex page shows both resets at the fixture times',
      p != {} and clock(codex_card['five_hour']['resets_at']) in p['texts'] and '1h 10m left' in p['texts']
      and p['texts'][-1] == time.strftime('%a %b ', time.localtime(codex_card['seven_day']['resets_at']))
      + str(time.localtime(codex_card['seven_day']['resets_at']).tm_mday) + ', ' + clock(codex_card['seven_day']['resets_at'])
      and p['bar'] == 17 and p['bar_width'] > 60, p)
claude_card = typical['week']
p = page('claude page')
check('S6: Claude page mirrors Codex: 5H segments, percent, reset clock and countdown, 7D bar and weekly reset date',
      p != {} and p['lead'][:3] == ['5H', '[segments]', '51%'] and clock(claude_card['five_hour']['resets_at']) in p['texts']
      and '51m left' in p['texts'] and p['lead'][-1] == '7D' and p['bar'] == 30 and p['after'][0] == '30%'
      and p['texts'][-1] == time.strftime('%a %b ', time.localtime(WEEK_RESET)) + str(time.localtime(WEEK_RESET).tm_mday)
      + ', ' + clock(WEEK_RESET) and p['bar_width'] > 60, p)
p = page('claude page at pace 120')
check('S6: Claude page at pace 120 shows a 100 s old reading undimmed, with no age',
      p != {} and not p['bar_dim'] and not any(x.startswith('↻') for x in p['texts']), p)
p = page('grok page with Grok Bot')
check('Grok page: fresh Grok Bot share inside the fill and other products after it',
      p != {} and 'Grok Bot 1%' in p['texts'] and '  ·  Build 3%' in p['texts'] and p['bot'] == 1.0 and p['bar'] == 18
      and not p['bot_dim'] and p['texts'][-1].startswith('resets '), p)
p = page('grok page without a Grok Bot row')
check('Grok page: a fresh response without a Grok Bot row means 0%',
      p != {} and 'Grok Bot 0%' in p['texts'] and '  ·  Build 3%' in p['texts'] and p['bot'] == 0, p)
p = page('grok page with no products')
check('Grok page: an empty product list shows Grok Bot 0% and nothing else',
      p != {} and 'Grok Bot 0%' in p['texts'] and not any('·' in x for x in p['texts']), p)
p = page('grok page stale')
check('Grok page: a stale share stays, dimmed, with its age',
      p != {} and 'Grok Bot 1%' in p['texts'] and any(x.replace(NNBSP, ' ').strip() == '↻ 25m' for x in p['after'])
      and 'bot~' in p['after_tones'] and p['bar_dim'] and p['bot_dim'], p)
p = page('grok page share aged out')
check('Grok page: a share past its freshness target by the clock dims with its age, like the total',
      p != {} and 'bot~' in p['after_tones'] and p['bot_dim'] and p['bar_dim']
      and any(x.replace(NNBSP, ' ').strip() == '↻ 3m' for x in p['after']), p)
p = page('grok page too many products')
check('Grok page: a product row that cannot fit gives way alone and is counted',
      p != {} and '  ·  Build 3%' in p['texts'] and '  +1' in p['texts'] and p['hidden_products'] == 1
      and not any('VeryLong' in x for x in p['texts']) and p['bar_width'] >= 60, p)
p = page('grok page with many products')
shown = [x for x in p.get('texts', []) if x.startswith('  ·  ')]
check('Grok page: many product rows settle with a +N that counts exactly the hidden ones',
      p != {} and p['hidden_products'] >= 1 and f"  +{p['hidden_products']}" in p['texts']
      and len(shown) + p['hidden_products'] == 14 and p['bar_width'] >= 24, p)
p = page('grok page after the reader reset it')
check("Grok page: the reader's post-reset card shows — with no bar or share",
      p != {} and p['texts'][0] == '—' and p['bar'] is None and p['bot'] is None, p)
p = page('grok page unavailable')
check('Grok page: no product data shows "Bot share unavailable"',
      p != {} and 'Bot share unavailable' in p['texts'] and p['bot'] is None and not any('Grok Bot' in x for x in p['texts']), p)
p = page('grok page malformed products')
check('Grok page: malformed product data reads as unavailable', p != {} and 'Bot share unavailable' in p['texts'], p)
p = page('grok page hides 0% products')
check('Grok page: products at 0% are hidden, names lose only their Grok prefix',
      p != {} and '  ·  Imagine 4%' in p['texts'] and not any('Build' in x for x in p['texts']), p)


def launch(tag, plan, until, *, timeout=20, extra_env=None, prepare=None):
    """Runs the verification app on a fixture until `until(events)` holds; returns (fixture, state, events)."""
    fixture = Fixture(guard(APP.parent / "reader/statusline.sh"), OUT, tag)
    state = fixture.root / "state"
    state.mkdir()
    activity = fixture.root / "activity.json"
    activity.write_text(json.dumps(plan))
    if prepare:
        prepare(fixture)
    env = os.environ | {"USAGE_TEST_STATE": str(state), "USAGE_TEST_ACTIVITY": str(activity),
                        "USAGE_TEST_CONFIG": str(fixture.config), "USAGE_TEST_READER": str(fixture.script)} | (extra_env or {})
    events = []
    try:
        with subprocess.Popen([str(EXE)], env=env, stdin=subprocess.DEVNULL, stderr=subprocess.PIPE) as app:
            try:
                deadline = time.monotonic() + timeout
                # A scenario that does work in `until` keeps it inside this deadline.
                fixture.deadline = deadline
                while time.monotonic() < deadline and app.poll() is None:
                    events = read_events(state / "events.jsonl")
                    if until(events, fixture):
                        break
                    time.sleep(0.05)
                time.sleep(0.2)
                events = read_events(state / "events.jsonl")
            finally:
                if app.poll() is None:
                    app.terminate()
                app.communicate(timeout=5)
    finally:
        fixture.close()
    return fixture, state, events


# Tile taps and pages in the running app.
def seed_tiles(fixture):
    fixture.rows.update(claude=(51, 30), codex=(27, 17), grok=(None, 18))


# Each gesture follows the logged event it depends on, so a slow Mac delays the sequence instead of breaking it.
def after(event, seconds, action, provider=None, detail=None):
    return {"on": {"event": event, **({"provider": provider} if provider else {}), **({"detail": detail} if detail else {})},
            "after": seconds, **action}


_, state, events = launch("tiles-pages", [
    {"after": 0.01, "providers": ["claude", "codex", "grok"]},
    {"after": 2.2, "tapAt": 100},
    after("tap-feedback", 0.6, {"snapshot": "tiles-overview"}),
    after("snapshot", 0.1, {"tapAt": 360}, detail="tiles-overview"),
    after("page-open", 0.7, {"snapshot": "page-codex"}, provider="codex"),
    after("page-close", 0.6, {"tapAt": 560}, provider="codex"),
    after("page-open", 0.7, {"snapshot": "page-grok"}, provider="grok"),
    after("snapshot", 0.1, {"tapAt": 300}, detail="page-grok"),
    after("page-close", 0.7, {"snapshot": "after-page"}, provider="grok"),
], lambda rows, _: any(r["event"] == "snapshot" and r["detail"].startswith("after-page ") for r in rows), timeout=30, prepare=seed_tiles)


def index(rows, event, provider=None, detail=None, start=0):
    return next((i for i, r in enumerate(rows) if i >= start and r["event"] == event
                 and (provider is None or r["provider"] == provider)
                 and (detail is None or r["detail"] == detail or r["detail"].startswith(detail + " "))), None)


tap = index(events, "tap")
codex_open = index(events, "page-open", "codex")
codex_close = index(events, "page-close", "codex")
grok_open = index(events, "page-open", "grok")
grok_close = index(events, "page-close", "grok")
ok = None not in (tap, codex_open, codex_close, grok_open, grok_close)
claude_tap = events[tap:codex_open] if ok else []
check("Claude tile tap refreshes all three providers and settles once",
      ok and {r["provider"] for r in claude_tap if r["event"] == "refresh-start" and r["detail"] == "manual"} == {"claude", "codex", "grok"}
      and sum(r["event"] == "tap-feedback" for r in claude_tap) == 1 and sum(r["event"] == "tap" for r in events) == 1,
      [(r["event"], r["provider"], r["detail"]) for r in claude_tap])
rings = [r for r in claude_tap if r["event"] == "ring"]
check("a Claude tap rings Claude, Codex, Grok as one sweep, 60 ms apart, once all three settle",
      ok and [r["provider"] for r in rings] == ["claude", "codex", "grok"]
      and all(0.04 <= b["uptime"] - a["uptime"] <= 0.12 for a, b in zip(rings, rings[1:]))
      and rings[0]["uptime"] >= max(r["uptime"] for r in claude_tap if r["event"] == "tap-feedback") - 0.01,
      [(r["provider"], round(r["uptime"] - rings[0]["uptime"], 3)) for r in rings] if rings else claude_tap)
codex_page = events[codex_open:codex_close] if ok else []
check("Codex tile tap opens its page and refreshes only Codex",
      ok and events[codex_open]["detail"] == "tap"
      and {r["provider"] for r in codex_page if r["event"] == "refresh-start"} == {"codex"}
      and all(r["detail"] == "manual" for r in codex_page if r["event"] == "refresh-start"),
      [(r["event"], r["provider"], r["detail"]) for r in codex_page])
check("Codex page returns after 6 s on its own (monotonic clock)",
      ok and events[codex_close]["detail"] == "timeout" and 5.95 <= events[codex_close]["uptime"] - events[codex_open]["uptime"] <= 6.5,
      events[codex_close] if ok else events)
check("a tap on the open Grok page returns at once",
      ok and events[grok_close]["detail"] == "tap" and events[grok_close]["uptime"] - events[grok_open]["uptime"] < 2,
      events[grok_close] if ok else events)
shots = {r["detail"].split(" ")[0]: (i, r["detail"]) for i, r in enumerate(events) if r["event"] == "snapshot"}
check("each snapshot shows what was on screen when it was taken",
      ok and all((state / f"{n}.png").is_file() for n in ("tiles-overview", "page-codex", "page-grok", "after-page"))
      and shots.get("tiles-overview", (0, ""))[1].endswith(" shows=strip") and shots.get("after-page", (0, ""))[1].endswith(" shows=strip")
      and shots.get("page-codex", (0, ""))[1].endswith(" shows=page:codex") and codex_open < shots["page-codex"][0] < codex_close
      and shots.get("page-grok", (0, ""))[1].endswith(" shows=page:grok") and grok_open < shots["page-grok"][0] < grok_close,
      {"shots": shots, "files": sorted(x.name for x in state.glob("*.png"))})


# S6: the Claude tile splits at the exact middle of the rect it is drawn in: left refreshes all three,
# right opens the Claude page (quiet Claude-only refresh, returns on a tap or after 6 s).
claude_tile = tiles('typical').get('claude', {})
mid = claude_tile.get('x', 0) + claude_tile.get('width', 0) / 2


def seeded_tiles(fixture):
    seed_tiles(fixture)
    fixture.command("all")


_, state, events = launch("claude-split", [
    {"after": 0.01, "providers": []},
    {"after": 1.0, "tapAt": mid - 1},
    after("tap-feedback", 0.6, {"tapAt": mid}),
    after("page-open", 0.7, {"snapshot": "page-claude"}, provider="claude"),
    after("snapshot", 0.1, {"tapAt": mid - 1}, detail="page-claude"),
    after("page-close", 0.7, {"tapAt": claude_tile.get('x', 0) + claude_tile.get('width', 0) - 1}, provider="claude", detail="tap"),
], lambda rows, _: any(r["event"] == "page-close" and r["detail"] == "timeout" for r in rows), timeout=30, prepare=seeded_tiles)
tap = index(events, "tap")
opened = index(events, "page-open", "claude")
closed = index(events, "page-close", "claude", "tap")
reopened = index(events, "page-open", "claude", start=(closed or 0) + 1)
timed_out = index(events, "page-close", "claude", "timeout")
ok = claude_tile != {} and None not in (tap, opened, closed, reopened, timed_out) and tap < opened < closed < reopened < timed_out
left = events[tap:opened] if ok else []
check("S6: a tap 1 pt left of the Claude tile's middle refreshes all three and opens no page",
      ok and {r["provider"] for r in left if r["event"] == "refresh-start" and r["detail"] == "manual"} == {"claude", "codex", "grok"}
      and not any(r["event"] == "page-open" for r in left), [(r["event"], r["provider"], r["detail"]) for r in events])
on_page = events[opened:closed] if ok else []
shot = next((r["detail"] for r in on_page if r["event"] == "snapshot"), "")
check("S6: a tap at the exact middle opens the Claude page and refreshes only Claude",
      ok and events[opened]["detail"] == "tap" and {r["provider"] for r in on_page if r["event"] == "refresh-start"} == {"claude"}
      and shot.startswith("page-claude ") and shot.endswith(" shows=page:claude") and (state / "page-claude.png").is_file(),
      [(r["event"], r["provider"], r["detail"]) for r in on_page])
check("S6: on the Claude page any tap returns (even on the refresh half), and without one it returns after 6 s",
      ok and not any(r["event"] == "refresh-start" and r["detail"] == "manual" and r["provider"] != "claude" for r in events[opened:reopened])
      and 5.95 <= events[timed_out]["uptime"] - events[reopened]["uptime"] <= 6.5,
      events[timed_out] if ok else [(r["event"], r["provider"], r["detail"]) for r in events])


# A tap while the reader's manual floor holds settles fresh when the readings are still fresh.
def recovering_claude(old_window):
    def prepare(fixture):
        fixture.rows.update(claude=(40, 20), codex=(12, 40), grok=(None, 10))
        # One success, then a failed manual request (503, not a 429): Claude is failing, with the 60 s manual floor.
        fixture.sequence["claude"] = [{}, {"status": 503, "retry": None}]
        fixture.command("claude")
        fixture.command("claude", "manual")
        fixture.command("codex", "manual")
        fixture.command("grok", "manual")
        if old_window:
            # Only the 5-hour reading is older than the poll interval; the weekly one stays fresh, so
            # a rule that took any fresh window would wrongly settle this tap green.
            path = fixture.cache / "statusline-claude-weekly.json"
            data = json.loads(path.read_text())
            data["five_hour_fetched_at"] = time.time() - 120
            path.write_text(json.dumps(data))
    fixture, _, events = launch("recovering-claude-" + ("old" if old_window else "fresh"), [
        {"after": 0.01, "providers": []},
        {"after": 1.2, "tap": True},
    ], lambda rows, _: any(r["event"] == "tap-feedback" for r in rows), prepare=prepare)
    feedback = [r["detail"] for r in events if r["event"] == "tap-feedback"]
    deferred = [r["detail"] for r in events if r["event"] == "refresh-deferred" and r["provider"] == "claude"]
    floor = deferred != [] and deferred[0].startswith("manual_floor ") and fixture.count["claude"] == 2
    if old_window:
        check("recovering Claude tapped with one window older than its poll interval stays amber",
              floor and len(feedback) == 1 and feedback[0].startswith("stale ") and "claude=manual_floor" in feedback[0],
              {"feedback": feedback, "deferred": deferred, "requests": fixture.count["claude"]})
    else:
        check("recovering Claude tapped within the manual floor with fresh readings settles fresh",
              floor and feedback == ["fresh"], {"feedback": feedback, "deferred": deferred, "requests": fixture.count["claude"]})


recovering_claude(False)
recovering_claude(True)


# App log: cache re-reads are logged only when what is shown changed; the file rotates by size.
def change_only(fixture):
    fixture.command("all")


steps = []
log_writes = iter([(12, 55), (12, 55), (12, 70)])
pending = {}


def read_started(row):
    """When a logged cache re-read (`cache-read started=<t> codex=<five>/<week>`) began."""
    return float(re.search(r"started=([0-9.]+)", row["detail"]).group(1))


def drive_log(rows, fixture):
    """One fixture write per poll, each after the app acknowledged a re-read that began after the
    previous write landed on disk; the scenario deadline bounds every wait."""
    if not any(r["event"] == "cache-render" for r in rows):
        return False
    if "written" in pending:
        reads = [r for r in rows if r["event"] == "cache-read" and read_started(r) >= pending["written"]]
        if not reads:
            return False
        steps.append(len([r for r in rows if r["event"] == "cache-observed"]))
        del pending["written"]
    codex = next(log_writes, None)
    if codex is None:
        return True
    fixture.rows["codex"] = codex
    fixture.advance("codex", age=0)
    # The write runs inside the scenario's deadline, not the fixture's longer default; with
    # under a second left the scenario stops and its check fails on the missing steps.
    left = fixture.deadline - time.monotonic()
    if left < 1:
        return True
    r = subprocess.run(fixture.args("codex", "manual"), input="{}", capture_output=True, text=True, timeout=left)
    assert r.returncode == 0, r.stderr
    # When the cache last changed on disk: the re-read that sees this write starts after it.
    pending["written"] = max(f.stat().st_mtime for f in fixture.cache.iterdir() if f.is_file())
    return False


_, state, events = launch("app-log", [{"after": 0.01, "providers": []}], drive_log, timeout=30, prepare=change_only)
observed = [r["detail"] for r in events if r["event"] == "cache-observed"]
check("cache re-reads are logged only when the strip changed, with the quiet ones counted",
      steps == [1, 1, 2] and len(observed) == 2 and all(re.fullmatch(r"skipped=\d+ gated=\d+", d) for d in observed)
      and int(observed[1].split()[0].split("=")[1]) >= 1, {"steps": steps, "observed": observed})


# S3: the app skips re-reading what its own refreshes wrote, and still applies another reader's write.
def external_codex(fixture, rows):
    """Another reader (a terminal status line) writes a new Codex card; returns when it landed on disk."""
    fixture.rows["codex"] = rows
    fixture.advance("codex", age=0)
    left = fixture.deadline - time.monotonic()
    r = subprocess.run(fixture.args("codex", "manual"), input="{}", capture_output=True, text=True, timeout=max(1, left))
    assert r.returncode == 0, r.stderr
    return max(f.stat().st_mtime for f in fixture.cache.iterdir() if f.is_file())


gate = {}


def drive_gate(rows, fixture):
    done = {r["provider"] for r in rows if r["event"] == "refresh-complete"}
    if "written" not in gate:
        if done != {"claude", "codex", "grok"}:
            return False
        gate.setdefault("settled_from", time.monotonic())
        if time.monotonic() - gate["settled_from"] < 1.5:
            return False  # let the folder events of the last refresh reach the gate
        gate["quiet_rows"] = len(rows)
        gate["written"] = external_codex(fixture, (33, 44))
        gate["written_at"] = time.monotonic()
        return False
    return any(r["event"] == "cache-observed" and r["time"] >= gate["written"] for r in rows) or time.monotonic() - gate["written_at"] > 3


def started_fixture(fixture):
    """Readings already on disk and due, so the app's first refreshes each make a request and write."""
    fixture.command("all")
    for provider in ("claude", "codex", "grok"):
        fixture.advance(provider, age=1000)


_, _, events = launch("cache-gate", [{"after": 0.01, "providers": ["claude", "codex", "grok"]}], drive_gate, timeout=30, prepare=started_fixture)
quiet = events[:gate.get("quiet_rows", 0)]
check("S3a: after the app's own refreshes no cache re-read is launched and the gate skips at least once",
      "quiet_rows" in gate and not any(r["event"] in ("cache-launch", "cache-read") for r in quiet) and any(r["event"] == "cache-skip" for r in quiet),
      [(r["event"], r["provider"], r["detail"]) for r in quiet])
reads = [r for r in events if r["event"] == "cache-read" and read_started(r) >= gate.get("written", 1e18)]
check("S3b: another reader's Codex card, written while nothing is in flight, is re-read within 1 s and the strip shows 33/44",
      len(reads) == 1 and reads[0]["time"] - gate["written"] <= 1 and reads[0]["detail"].endswith(" codex=33.0/44.0"),
      {"reads": reads, "written": gate.get("written")})

held = {}


def drive_held(rows, fixture):
    started = any(r["event"] == "refresh-start" and r["provider"] == "claude" for r in rows)
    done = {r["provider"] for r in rows if r["event"] == "refresh-complete"}
    if "written" not in held:
        if not started or not {"codex", "grok"} <= done or "claude" in done:
            return False
        held["begun"] = time.time()
        held["written"] = external_codex(fixture, (34, 45))
        held["at"] = time.monotonic()
        return False
    if "released" not in held:
        landed = any(r["event"] == "cache-read" and r["detail"].endswith(" codex=34.0/45.0") for r in rows)
        if not landed and time.monotonic() - held["at"] < 1.5:
            return False
        held["before_release"] = len(rows)
        held["released"] = time.monotonic()
        fixture.hold["claude"].set()
        return False
    if "claude" not in done:
        return time.monotonic() - held["released"] > 4
    held.setdefault("done_at", time.monotonic())
    return time.monotonic() - held["done_at"] > 1.2  # let the Claude run's own folder events reach the gate


def hold_claude(fixture):
    import threading
    started_fixture(fixture)
    fixture.hold["claude"] = threading.Event()


_, _, events = launch("cache-gate-inflight", [{"after": 0.01, "providers": ["claude", "codex", "grok"]}], drive_held, timeout=30, prepare=hold_claude)
before = events[:held.get("before_release", 0)]
claude_done = index(events, "refresh-complete", "claude")
# The re-read may begin while the other reader is still finishing its run, so it counts from the run's start.
early = [r for r in before if r["event"] == "cache-read" and r["detail"].endswith(" codex=34.0/45.0") and read_started(r) >= held.get("begun", 1e18)]
check("S3c: another reader's card written during a held Claude refresh is applied at once, without waiting for it",
      "released" in held and claude_done is not None and early != [] and early[0]["time"] - held["written"] <= 1,
      [(r["event"], r["provider"], r["detail"]) for r in events])
after_claude = events[claude_done + 1:] if claude_done is not None else []
check("S3c: the held Claude refresh's own writes are gated after it completes (no re-read launched, a skip logged)",
      claude_done is not None and not any(r["event"] == "cache-launch" for r in after_claude) and any(r["event"] == "cache-skip" for r in after_claude),
      [(r["event"], r["provider"], r["detail"]) for r in after_claude])


_, state, _ = launch("app-log-rotation", [{"after": 0.01, "providers": []}] + [{"after": 0.5 + i / 10, "health": True} for i in range(6)],
                     lambda rows, f: (f.root / "state/events.jsonl.1").is_file() and len(rows) >= 1, timeout=8,
                     extra_env={"USAGE_TEST_LOG_MAX_BYTES": "600"})
current, older = state / "events.jsonl", state / "events.jsonl.1"
lines = (current.read_text().splitlines() if current.is_file() else []) + (older.read_text().splitlines() if older.is_file() else [])
check("the app log appends JSON lines and rotates to one older file by size",
      older.is_file() and not (state / "events.jsonl.1.1").exists() and lines != []
      and all(isinstance(json.loads(x), dict) for x in lines) and (not current.is_file() or current.stat().st_size <= 600 or len(current.read_text().splitlines()) == 1),
      {"files": sorted(x.name for x in state.iterdir()), "size": current.stat().st_size if current.is_file() else None})


# The app ships its own reader: the bundled copy equals the repository reader and no path is recorded.
bundled = APP / 'Contents/Resources/statusline.sh'
source = Path(__file__).resolve().parent.parent / 'statusline/statusline.sh'
info = plistlib.loads((APP / 'Contents/Info.plist').read_bytes())
check('bundle carries the reader in Resources, executable and identical to the source',
      bundled.is_file() and os.access(bundled, os.X_OK) and bundled.read_bytes() == source.read_bytes(), str(bundled))
check('Info.plist records no reader path', 'UsageReaderPath' not in info, sorted(info))
(OUT / 'app-rules-results.json').write_text(json.dumps({'checks': results}, indent=2))
failed = [x for x in results if x['result'] != 'pass']
print(f'app rules: {len(results) - len(failed)}/{len(results)} passed')
for x in failed: print('FAIL', json.dumps(x)[:600])
sys.exit(1 if failed else 0)
